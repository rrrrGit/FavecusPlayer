import SwiftUI

// MARK: 保存

/// 保存（ダウンロード）の一覧：保存中・失敗・保存済み。取り消し・もう一度・削除ができる。
struct DownloadsTab: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    @Binding var showPlayer: Bool

    var body: some View {
        NavigationStack {
            Group {
                if let downloads = services.downloads {
                    DownloadsList(store: store, downloads: downloads, stopPlayback: { services.player?.stop() })
                } else {
                    VStack { Spacer(); Text("保存を使えません").foregroundStyle(.secondary); Spacer() }.frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("保存")
        }
        .miniPlayer(services, showPlayer: $showPlayer)
    }
}

private struct DownloadItem: Identifiable {
    let entry: EntryItem
    let key: String
    let record: DeviceMediaRecord
    var id: String { record.id }
}

private struct DownloadListSnapshot {
    var active: [DownloadItem] = []
    var problems: [DownloadItem] = []
    var saved: [DownloadItem] = []
    var savedCount = 0
    var savedBytes: Int64 = 0
    var busy = false
}

private struct DownloadsList: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var downloads: DownloadService
    let stopPlayback: () -> Void
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @State private var candidates: [DownloadService.Duplicate] = []
    @State private var confirmOrganize = false
    @State private var confirmDeleteAll = false
    @State private var now = Date()
    @State private var reloading = false
    @State private var free: Int64?
    @State private var snapshot = DownloadListSnapshot()
    /// 一覧に出す件数の上限（超えた分は、記録だけが残り、一覧には出さない）。
    private static let problemLimit = 10
    private static let savedLimit = 50

    private func summaryText(savedBytes: Int64) -> String {
        let saved = ByteCountFormatter.string(fromByteCount: savedBytes, countStyle: .file)
        guard let free else { return "保存済み \(saved)" }
        return "保存済み \(saved)・空き \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))"
    }

    /// 進み具合（downloads.progress）の連続更新ごとに全プレイリスト走査・ソートを繰り返さないよう、状態変化時だけ集計する。
    private func refreshSnapshot() {
        var seen = Set<String>()
        var active: [DownloadItem] = []
        var problems: [DownloadItem] = []
        var saved: [DownloadItem] = []
        for entry in store.document?.playlists.flatMap(\.entries) ?? [] where entry.type == "bilibili" {
            guard let key = downloads.entryKeys[entry.id] else { continue }
            for kind in ["audio", "video"] {
                guard let record = downloads.record(key: key, kind: kind), record.state != .notDownloaded, seen.insert(record.id).inserted else { continue }
                let item = DownloadItem(entry: entry, key: key, record: record)
                if record.state.inProgress { active.append(item) }
                else if downloads.isRecentProblem(record, now: now) { problems.append(item) }
                else if record.state == .completed { saved.append(item) }
            }
        }
        problems.sort { $0.record.updatedAt > $1.record.updatedAt }
        saved.sort { $0.record.updatedAt > $1.record.updatedAt }
        var savedCount = 0
        var savedBytes: Int64 = 0
        var busy = false
        for record in downloads.records.values {
            if record.state == .completed {
                savedCount += 1
                savedBytes += record.bytes
            } else if record.state.inProgress {
                busy = true
            }
        }
        snapshot = DownloadListSnapshot(active: active, problems: problems, saved: saved, savedCount: savedCount, savedBytes: savedBytes, busy: busy)
    }

    var body: some View {
        let active = snapshot.active
        let problems = snapshot.problems
        let saved = snapshot.saved
        let savedCount = snapshot.savedCount
        let savedBytes = snapshot.savedBytes
        let busy = snapshot.busy
        return List {
            Section {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summaryText(savedBytes: savedBytes)).font(.caption).foregroundStyle(Theme.muted)
                        if busy && savedCount > 0 { Text("保存中のものがあるため、削除できません。").font(.caption2).foregroundStyle(Theme.muted) }
                    }
                    Spacer()
                    // 更新ボタンの左に、すべてのオフライン用データを削除するゴミ箱を横並びで置く（押すと確認を挟む）
                    HStack(spacing: 0) {
                        Button { confirmDeleteAll = true } label: {
                            Image(systemName: "trash").frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .tint(.red)
                        .disabled(busy || downloads.organizing || savedCount == 0)
                        .accessibilityLabel("すべてのオフライン用データを削除")
                        Button {
                            Task {
                                reloading = true
                                await downloads.reload()
                                free = downloads.freeBytes()
                                reloading = false
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise").frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(reloading)
                        .accessibilityLabel("更新")
                    }
                }
                Button(downloads.organizing ? "重複音声を確認中…" : "動画と重複する音声を整理") {
                    candidates = downloads.duplicates
                    if candidates.isEmpty { downloads.message = "重複する保存音声はありません。" }
                    else { confirmOrganize = true }
                }
                .disabled(busy || downloads.organizing)
                .confirmationDialog("候補は\(candidates.count)件です。動画の音声と長さ・音質を確認し、単独の音声ファイルだけを削除します。元に戻せません。", isPresented: $confirmOrganize, titleVisibility: .visible) {
                    Button("確認して重複音声を削除", role: .destructive) {
                        Task {
                            await downloads.organize(candidates)
                            free = downloads.freeBytes()
                        }
                    }
                    Button("キャンセル", role: .cancel) {}
                }
                Toggle("Wi-Fi接続時のみ保存", isOn: $wifiOnly)
            }
            if let message = downloads.message, !message.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Text(message).font(.footnote).foregroundStyle(Theme.warning)
                        Spacer(minLength: 4)
                        Button("閉じる") { downloads.message = nil }.font(.caption)
                    }
                }
            }
            if !active.isEmpty {
                Section { ForEach(active) { row($0) } } header: { SectionLabel(text: "保存中") }
            }
            if !problems.isEmpty {
                Section {
                    ForEach(problems.prefix(Self.problemLimit)) { row($0) }
                } header: {
                    SectionLabel(text: "保存できなかったもの")
                } footer: {
                    if problems.count > Self.problemLimit { Text("他 \(problems.count - Self.problemLimit) 件は表示していません（記録は残っています）。") }
                }
            }
            Section {
                if saved.isEmpty { Text("保存した曲はありません").foregroundStyle(.secondary) }
                ForEach(saved.prefix(Self.savedLimit)) { row($0) }
            } header: {
                SectionLabel(text: "保存済み")
            } footer: {
                if saved.count > Self.savedLimit { Text("新しい \(Self.savedLimit) 件を表示しています（他 \(saved.count - Self.savedLimit) 件は、曲のメニューから確認できます）。") }
            }
        }
        .confirmationDialog(
            "保存した音声・動画 \(savedCount)件（\(ByteCountFormatter.string(fromByteCount: savedBytes, countStyle: .file))）を、この端末から削除します。曲やプレイリストは消えません。再生を停止します。元に戻せません。",
            isPresented: $confirmDeleteAll, titleVisibility: .visible
        ) {
            Button("すべて削除", role: .destructive) {
                Task {
                    stopPlayback()
                    _ = await downloads.removeAllOffline()
                    free = downloads.freeBytes()
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .onAppear { free = downloads.freeBytes(); now = Date(); refreshSnapshot() }
        .onChange(of: downloads.records) { _ in refreshSnapshot() }
        .onChange(of: downloads.entryKeys) { _ in refreshSnapshot() }
        .onChange(of: store.document) { _ in refreshSnapshot() }
        .onChange(of: now) { _ in refreshSnapshot() }
        .task {
            // 一定時間を過ぎた失敗の表示を消す。この画面を開いている間は、受信が止まった取得も検知する
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { break }
                now = Date()
                free = downloads.freeBytes()
                await downloads.reconcile()
            }
        }
    }

    @ViewBuilder
    private func row(_ item: DownloadItem) -> some View {
        let record = item.record
        VStack(alignment: .leading, spacing: 4) {
            Text(item.entry.title.isEmpty ? "（無題）" : item.entry.title).lineLimit(2)
            HStack(spacing: 8) {
                Text(detail(record)).font(.caption).textSelection(.enabled).foregroundStyle(record.state == .failed ? Theme.warning : Theme.muted).lineLimit(2)
                if record.state.inProgress {
                    if let value = downloads.progress[record.id] { ProgressView(value: value).frame(maxWidth: 80) } else { ProgressView().controlSize(.mini) }
                }
            }
        }
        .contextMenu {
            if let text = record.message { Button { Clipboard.copy(text) } label: { Label("エラーの内容をコピー", systemImage: "doc.on.doc") } }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if record.state.inProgress {
                Button("取り消し", role: .destructive) { downloads.cancel(key: item.key, kind: record.kind) }
            } else if record.state == .completed {
                Button("削除", role: .destructive) { Task { await downloads.remove(key: item.key, kind: record.kind) } }
            } else {
                Button("削除", role: .destructive) { Task { await downloads.remove(key: item.key, kind: record.kind) } }
                Button("もう一度") { downloads.save(entry: item.entry, kind: record.kind) }.tint(.blue)
            }
        }
    }

    private func detail(_ record: DeviceMediaRecord) -> String {
        let kind = record.kind == "video" ? "動画" : "音声"
        switch record.state {
        case .completed: return "\(kind)・" + (record.kind == "video" && record.quality > 0 ? "\(record.quality)p・" : "") + ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file)
        case .failed: return "\(kind)・" + (record.message ?? "保存に失敗しました。")
        case .cancelled: return "\(kind)・取り消しました"
        case .preparing:
            if let message = record.message, !message.isEmpty { return "\(kind)・\(message)" }
            return "\(kind)・準備中"
        case .downloading: return "\(kind)・取得中"
        case .processing, .validating: return "\(kind)・仕上げ中"
        case .notDownloaded: return kind
        }
    }
}

// MARK: 設定

struct SettingsTab: View {
    @ObservedObject var store: LibraryStore
    let hasImporter: Bool
    let hasExporter: Bool
    let hasSync: Bool
    let hasBilibili: Bool
    let services: Services
    @Binding var showPlayer: Bool
    let openPicker: () -> Void
    let openExport: () -> Void
    let openSync: () -> Void
    let openBilibili: () -> Void
    let openDiagnostics: () -> Void
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @AppStorage("downloadVideoHeight") private var videoHeight = 720
    @AppStorage("weightedShuffle") private var weighted = true
    @AppStorage("volumeLeveling") private var leveling = true
    @State private var confirmResetCounts = false

    var body: some View {
        NavigationStack {
            List {
                Section("アカウントと同期") {
                    if hasSync { Button { openSync() } label: { Label("プレイリストの同期", systemImage: "arrow.triangle.2.circlepath") } }
                    if hasBilibili { Button { openBilibili() } label: { Label("Bilibiliのログイン", systemImage: "person.crop.circle") } }
                }
                Section("データ") {
                    if hasImporter { Button { openPicker() } label: { Label("ZIPを取り込む", systemImage: "square.and.arrow.down") } }
                    if hasExporter { Button { openExport() } label: { Label("ZIPへ出力する", systemImage: "square.and.arrow.up") } }
                    NavigationLink { TitleCleanupWordsView(store: store) } label: { Label("自動消去単語", systemImage: "text.badge.minus") }
                    NavigationLink { ArtworkRefreshView(store: store, artwork: services.artwork, downloads: services.downloads) } label: { Label("サムネイルの更新・管理", systemImage: "photo.on.rectangle.angled") }
                    NavigationLink { ShareShortcutGuideView() } label: { Label("共有シートから曲を追加", systemImage: "arrow.up.right.square") }
                }
                Section {
                    Toggle("Wi-Fi接続時のみ保存", isOn: $wifiOnly)
                    Picker("動画の画質", selection: $videoHeight) {
                        ForEach(DownloadService.heightChoices, id: \.self) { Text("\($0)p").tag($0) }
                    }
                } header: {
                    Text("保存")
                } footer: {
                    Text("動画を保存するときの画質です。選んだ画質がない動画は、近い画質で保存します。保存済みの動画の画質は変わりません（変えるときは、保存を削除してから保存し直します）。")
                }
                if let counts = services.player?.counts {
                    Section {
                        Toggle("最近聴いていない曲を優先する", isOn: Binding(get: { weighted }, set: { value in weighted = value; counts.setWeighted(value) }))
                        Button("再生回数をリセット", role: .destructive) { confirmResetCounts = true }
                    } header: {
                        Text("シャッフル")
                    } footer: {
                        Text("直近に再生した曲や手動で飛ばした曲は後ろに回りやすくなります。お気に入りと再生回数も考慮します。同じ動画・パートは、別のリストでも共通の回数です。プレイリストの同期を有効にすると、Windows版とも共通になります（ローカルの曲は、この端末だけ）。リセットは、次にシャッフルを始めたときから反映されます。")
                    }
                }
                Section {
                    Toggle("曲ごとの音量差を自動で揃える", isOn: $leveling)
                    LevelSampleControls {
                        if services.player?.isPlayingNow == true { services.player?.pause() }
                    }
                } header: {
                    Text("音量")
                } footer: {
                    Text("小さい曲は大きく、大きい曲は小さくします。保存曲はダウンロード時、未保存の曲は再生時に測定します。")
                }
                Section("自動リストと統計") {
                    if let autoSettings = services.player?.autoSettings {
                        NavigationLink { AutoListSettingsView(store: autoSettings, player: services.player) } label: { Label("自動リストの設定", systemImage: "list.bullet.rectangle") }
                    }
                    NavigationLink { StatsView(player: services.player) } label: { Label("再生統計", systemImage: "chart.bar.xaxis") }
                    NavigationLink { AuditView(store: store, player: services.player) } label: { Label("ライブラリの点検", systemImage: "checklist") }
                }
                Section("最近削除") {
                    NavigationLink { TrashView(store: store) } label: { Label("最近削除", systemImage: "trash.circle") }
                }
                Section("アプリ") {
                    Button { openDiagnostics() } label: { Label("診断", systemImage: "stethoscope") }
                    LabeledContent("バージョン", value: AppInfo.versionText)
                }
            }
            .buttonStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("設定")
            .confirmationDialog("再生回数をすべて0に戻します。同期している他の端末の回数も、同じように0になります。元に戻せません。", isPresented: $confirmResetCounts, titleVisibility: .visible) {
                Button("リセットする", role: .destructive) { Task { await services.player?.counts?.reset() } }
                Button("キャンセル", role: .cancel) {}
            }
        }
        .miniPlayer(services, showPlayer: $showPlayer)
    }
}

/// iOS標準の「ショートカット」アプリから、Bilibiliの「共有」→「もっと」で楽曲追加画面を開くための案内。
/// App Extensionを増やさずAltStoreのApp ID上限を消費しない構成。
struct ShareShortcutGuideView: View {
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Text("Bilibiliアプリの「共有」→「もっと」から FavecusPlayer の楽曲追加画面を開けます。iOS標準の「ショートカット」アプリで1回だけ設定してください（App IDは消費しません）。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
            Section("ショートカットの作り方") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. 「ショートカット」アプリを開き、右上の「＋」で新規作成（名前例：FavecusPlayerに追加）")
                    Text("2. 画面下の「i」（詳細）→「共有シートに表示」をオンにし、受け入れる種類を「URL・テキスト」にする")
                    Text("3. アクション「URLをエンコード」を追加し、入力に「ショートカットの入力」を選ぶ")
                    Text("4. アクション「URL」を追加し、下の文字列の後ろに「URLエンコードされたテキスト」を繋げる")
                    Text("5. アクション「URLを開く」を追加し、手順4の「URL」を指定する")
                }
                .font(.footnote)
                .foregroundStyle(Theme.text)
                .padding(.vertical, 4)
            }
            Section("手順4で使うURLの先頭") {
                Text(IncomingAddLink.templateURL)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(Theme.accent)
                    .textSelection(.enabled)
                Button {
                    Clipboard.copy(IncomingAddLink.templateURL)
                    copied = true
                } label: {
                    Label(copied ? "コピーしました" : "URLの先頭をコピー", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                Button {
                    if let url = URL(string: "shortcuts://") { openURL(url) }
                } label: {
                    Label("「ショートカット」アプリを開く", systemImage: "arrow.up.forward.app")
                }
            }
            Section("使い方") {
                Text("Bilibiliの動画画面で「共有」→「もっと」を押し、下側の一覧から作成したショートカットを選ぶと、URLが入った状態で FavecusPlayer の楽曲追加画面が開きます。よく使う場合は「アクションを編集」から上部に固定できます。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("共有シートから曲を追加")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 曲名から自動で取り除く語句の設定（PC版と同期。最大200語句）。
struct TitleCleanupWordsView: View {
    @ObservedObject var store: LibraryStore
    @State private var draft = ""

    private var words: [String] { store.document?.settings?.titleCleanupWords ?? [] }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    TextField("例：ニコカラ、純k投屏", text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { addWord() }
                    Button("追加") { addWord() }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || words.count >= 200)
                }
            } header: {
                Text("自動消去する語句（\(words.count) / 200）")
            } footer: {
                Text("登録した語句に一致する部分を曲名から自動で取り除きます。PC版と同期されます。追加した語句は既存の曲名にも適用されます。")
            }
            Section("登録済みの語句") {
                if words.isEmpty {
                    Text("登録されている語句はありません").font(.footnote).foregroundStyle(Theme.muted)
                } else {
                    ForEach(words, id: \.self) { word in
                        HStack {
                            Text(word)
                            Spacer()
                            Button(role: .destructive) { removeWord(word) } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(word)を削除")
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("自動消去単語")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func addWord() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, words.count < 200 else { return }
        let lower = trimmed.lowercased()
        if words.contains(where: { $0.lowercased() == lower }) { draft = ""; return }
        let next = words + [trimmed]
        draft = ""
        Task { await store.applyTitleCleanupWords(next, updatedAt: Int(Date().timeIntervalSince1970 * 1000), bySync: false, applyExisting: true) }
    }

    private func removeWord(_ word: String) {
        let next = words.filter { $0 != word }
        Task { await store.applyTitleCleanupWords(next, updatedAt: Int(Date().timeIntervalSince1970 * 1000), bySync: false, applyExisting: false) }
    }
}

/// 古いサムネイルキャッシュを一括削除して全曲を最新画質（最大1920px＋スマートクロップ焦点）で再取得・再生成する管理画面。
struct ArtworkRefreshView: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var artwork: ArtworkStore
    let downloads: DownloadService?

    var body: some View {
        Group {
            if let downloads {
                ArtworkRefreshContent(store: store, artwork: artwork, downloads: downloads)
            } else {
                List {
                    Section {
                        Text("サムネイルの更新機能を利用できません。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.background)
            }
        }
        .navigationTitle("サムネイルの更新・管理")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ArtworkRefreshContent: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var artwork: ArtworkStore
    @ObservedObject var downloads: DownloadService
    @State private var cacheSummary: (files: Int, bytes: Int64) = (0, 0)
    @State private var confirmRebuild = false

    private var allEntries: [EntryItem] {
        store.document?.playlists.flatMap(\.entries) ?? []
    }

    private var isRunning: Bool {
        downloads.artworkRefresh?.isRunning == true
    }

    var body: some View {
        List {
            Section {
                LabeledContent("保存済みキャッシュ") {
                    Text("\(cacheSummary.files)件・\(ByteCountFormatter.string(fromByteCount: cacheSummary.bytes, countStyle: .file))")
                        .foregroundStyle(Theme.muted)
                        .monospacedDigit()
                }
            } header: {
                Text("現在の状態")
            } footer: {
                Text("旧版で保存された低画質サムネイルを含むサムネイル専用キャッシュのみが対象です。曲・プレイリスト・保存済みの動画や音声ファイルは削除されません。")
            }

            if let progress = downloads.artworkRefresh {
                Section("更新の状況") {
                    if progress.isRunning {
                        VStack(alignment: .leading, spacing: 8) {
                            if progress.total > 0 {
                                ProgressView(value: Double(progress.done), total: Double(progress.total))
                                    .tint(Theme.accent)
                                Text("更新中：\(progress.done) / \(progress.total)曲（更新 \(progress.updated)件・未取得 \(progress.failed)件）")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.text)
                                    .monospacedDigit()
                            } else {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text(progress.currentTitle.isEmpty ? "準備しています…" : progress.currentTitle)
                                        .font(.footnote)
                                        .foregroundStyle(Theme.text)
                                }
                            }
                            if progress.total > 0, !progress.currentTitle.isEmpty {
                                Text(progress.currentTitle)
                                    .font(.caption)
                                    .foregroundStyle(Theme.muted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)

                        Button("更新を中止", role: .destructive) {
                            downloads.cancelArtworkRefresh()
                        }
                    } else if let status = progress.statusMessage, !status.isEmpty {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(Theme.text)
                    }
                }
            }

            Section {
                Button {
                    confirmRebuild = true
                } label: {
                    Label("古いサムネイルを削除してすべて更新", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(isRunning)

                Button {
                    downloads.rebuildAllArtwork(entries: allEntries, mediaDirectory: store.mediaDirectory, clearExisting: false)
                } label: {
                    Label("未取得のサムネイルのみ取得", systemImage: "photo.badge.plus")
                }
                .disabled(isRunning)
            } header: {
                Text("操作")
            } footer: {
                Text("「古いサムネイルを削除してすべて更新」は、古い低画質画像をすべて削除したあと、ライブラリ内の全曲を最新画質（最大1920px・スマートクロップ対応）で取得し直します。途中で中止した場合や制限がかかった場合は、「未取得のサムネイルのみ取得」から続きを再開できます。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .onAppear { refreshSummary() }
        .onChange(of: artwork.revision) { _ in refreshSummary() }
        .onChange(of: downloads.artworkRefresh?.isRunning) { _ in refreshSummary() }
        .confirmationDialog(
            "保存済みのサムネイル画像（古い低画質画像を含む）をすべて削除し、ライブラリ内の全曲を最新画質で取得し直します。曲・プレイリスト・保存済みの動画や音声は消えません。",
            isPresented: $confirmRebuild,
            titleVisibility: .visible
        ) {
            Button("削除してすべて更新", role: .destructive) {
                downloads.rebuildAllArtwork(entries: allEntries, mediaDirectory: store.mediaDirectory, clearExisting: true)
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    private func refreshSummary() {
        cacheSummary = artwork.cacheSummary()
    }
}
