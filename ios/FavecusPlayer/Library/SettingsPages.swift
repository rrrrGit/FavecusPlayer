import SwiftUI

// 設定のページのうち、再生・保存・共有メニュー・曲名から消す語句・サムネイル。
// 記録と自動リストは InsightsViews、点検は AuditViews、最近削除は TrashView、同期・bilibili・書き出しは、それぞれのフォルダーにある。

// MARK: 再生

struct PlaybackPage: View {
    let player: PlaybackEngine?
    @AppStorage("weightedShuffle") private var weighted = true
    @AppStorage("volumeLeveling") private var leveling = true

    var body: some View {
        SettingsPage("再生") {
            RowGroup("音量") {
                SwitchRow("曲ごとの音量をそろえる", help: "小さい曲は大きく、大きい曲は小さくします。", isOn: $leveling).rowCard()
                LevelSampleControls { if player?.isPlayingNow == true { player?.pause() } }
            }
            if let counts = player?.counts {
                RowGroup("シャッフル") {
                    SwitchRow("最近聴いていない曲を優先する", help: "再生回数、最後に聴いた日、お気に入りをもとに順番を決めます。", isOn: Binding(get: { weighted }, set: { weighted = $0; counts.setWeighted($0) }))
                        .rowCard()
                    ValueRow("再生回数") {
                        ConfirmButton(label: "リセット", title: "再生回数をリセット", message: "すべての曲を0回に戻します。同期しているほかの端末も0回になります。元に戻せません。", button: "リセット") {
                            Task {
                                await counts.reset()
                                Toast.show("再生回数をリセットしました。")
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: 保存

struct DownloadPage: View {
    @ObservedObject var store: LibraryStore
    let downloads: DownloadService?
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @AppStorage("downloadVideoHeight") private var videoHeight = 720
    @AppStorage("downloadPreferHEVC") private var preferHEVC = false
    @AppStorage("mergeAudioVideo") private var mergeAudioVideo = true
    @AppStorage("audioForStillVideo") private var audioForStillVideo = true

    var body: some View {
        SettingsPage("保存") {
            RowGroup("保存するとき") {
                SwitchRow("Wi-Fiのときだけ保存", isOn: $wifiOnly).rowCard()
                PickRow(title: "動画の画質", options: DownloadService.heightChoices.map { ($0, "\($0)p") }, value: videoHeight, help: "選んだ画質がない動画は、近い画質で保存します。") { videoHeight = $0 }
                    .rowCard()
                SwitchRow("容量を小さくする", help: "HEVCという形式で保存します。画質はほとんど変わりません。PCでは再生できないことがあります。この形式がない動画は、480pまでの画質で保存します。", isOn: $preferHEVC)
                    .rowCard()
                SwitchRow("音声と動画を1つのファイルにまとめる", help: "保存済みの音声があれば使い回し、動画の保存が終わると、音声だけのファイルを消します。", isOn: $mergeAudioVideo)
                    .rowCard()
                SwitchRow("静止画だけの動画は音声で保存する", help: "リストの保存と自動保存のときに使います。1曲だけ保存するときは、選んだ形式で保存します。", isOn: $audioForStillVideo)
                    .rowCard()
            }
            if let downloads {
                RowGroup("容量を減らす") {
                    DuplicateAudioRow(downloads: downloads)
                    UnreferencedRow(store: store, downloads: downloads)
                }
            }
        }
    }
}

/// 動画と音声の両方を保存している曲の、音声だけのファイルを消す。
private struct DuplicateAudioRow: View {
    @ObservedObject var downloads: DownloadService
    @State private var result: String?

    private var busy: Bool { downloads.organizing || downloads.batch != nil || downloads.records.values.contains { $0.state.inProgress } }

    var body: some View {
        let bytes = downloads.duplicateAudioBytes
        VStack(alignment: .leading, spacing: 0) {
            ValueRow("動画と重複する音声", value: downloads.organizing ? "削除しています…" : (bytes > 0 ? byteText(bytes) : "なし")) {
                ConfirmButton(label: "削除", title: "重複する音声を削除", message: "同じ曲の動画が正しく再生できることを確かめてから、音声だけのファイルを削除します。", button: "削除") {
                    let targets = downloads.duplicates
                    Task {
                        guard let done = await downloads.organize(targets) else { return }
                        result = "\(byteText(done.bytes))を削除しました。" + (done.kept > 0 ? "\(done.kept)件は、使用中などのため残しました。" : "")
                    }
                }
                .disabled(bytes == 0 || busy)
            }
            if let result { Note(result) }
        }
    }
}

/// どのリストにもない曲の、音声・動画・サムネイルを消す。
private struct UnreferencedRow: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var downloads: DownloadService
    @State private var found: DownloadService.Unreferenced?
    @State private var working = true
    @State private var result: String?

    private var busy: Bool { working || downloads.organizing || !downloads.downloadQueue.isEmpty || downloads.records.values.contains { $0.state.inProgress } }
    private var value: String {
        if working { return "確認しています…" }
        guard let found else { return "確認できません" }
        return found.isEmpty ? "なし" : byteText(found.bytes + found.imageBytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ValueRow("どのリストにもない保存データ", value: value) {
                ConfirmButton(label: "削除", title: "保存データを削除", message: "「最近削除」にある曲の分も削除します。その曲を戻したときは、保存し直しが必要です。", button: "削除", run: remove)
                    .disabled(busy || found?.isEmpty != false)
            }
            if let result { Note(result) }
        }
        .task { await check() }
    }

    private func check() async {
        found = await downloads.unreferencedDownloads(in: store.document)
        working = false
    }

    private func remove() {
        guard let found, !working else { return }
        working = true
        Task {
            if let removed = await downloads.removeUnreferenced(found, document: { store.document }) {
                let kept = found.count - removed.count + found.images.count - removed.images
                result = "\(byteText(removed.bytes + removed.imageBytes))を削除しました。" + (kept > 0 ? "\(kept)件は、使用中などのため残しました。" : "")
            } else {
                result = "曲の一覧を確認できなかったため、何も削除していません。少し待ってから、もう一度お試しください。"
            }
            await check()
        }
    }
}

// MARK: 共有メニューから曲を追加

/// iOS標準の「ショートカット」アプリから、bilibiliの「共有」で曲の追加の画面を開くための案内。
/// App Extensionを増やさず、AltStoreのApp IDの上限を使わない構成。
struct ShareGuidePage: View {
    @Environment(\.openURL) private var openURL

    private let steps = [
        "「ショートカット」アプリの右上の「＋」を押す",
        "下の「i」を押し、「共有シートに表示」をオンにする",
        "「URLエンコード」を追加し、入力に「ショートカットの入力」を選ぶ",
        "「URL」を追加し、下の文字を貼って、その後ろに「URLエンコードされたテキスト」をつなげる",
        "「URLを開く」を追加する"
    ]

    var body: some View {
        SettingsPage("共有メニューから曲を追加") {
            Note("bilibiliアプリの「共有」から、曲を直接追加できます。最初に1回だけ、「ショートカット」アプリで準備します。")
            RowGroup("準備") {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text("\(index + 1)").monospacedDigit().foregroundStyle(Theme.accent)
                        Text(step).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 15)).padding(.vertical, 6)
                    .rowCard()
                }
            }
            RowGroup("手順4で貼る文字") {
                HStack(spacing: 12) {
                    Text(IncomingAddLink.templateURL).font(.system(size: 13, design: .monospaced)).foregroundStyle(Theme.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("コピー") {
                        Clipboard.copy(IncomingAddLink.templateURL)
                        Toast.show("コピーしました。")
                    }
                    .buttonStyle(SmallButtonStyle())
                }
                .rowCard()
            }
            Button("「ショートカット」を開く") { if let url = URL(string: "shortcuts://") { openURL(url) } }
                .buttonStyle(SmallButtonStyle(kind: .main, fills: true))
        }
    }
}

// MARK: 曲名から消す語句

/// 曲名から自動で消す語句（PC版と同期する。200語まで）。
struct TitleWordsPage: View {
    @ObservedObject var store: LibraryStore
    @State private var draft = ""
    @State private var problem: String?
    @State private var busy = false
    @State private var showsHelp = false
    @State private var anchor = PopupAnchor()

    private var words: [String] { store.document?.settings?.titleCleanupWords ?? [] }
    private var word: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 入力した語句を含む曲名の数。
    private var hits: Int {
        let word = self.word.lowercased()
        guard !word.isEmpty else { return 0 }
        return (store.document?.playlists ?? []).reduce(0) { $0 + $1.entries.filter { $0.title.lowercased().contains(word) }.count }
    }

    var body: some View {
        let hits = self.hits
        SettingsPage("曲名から消す語句") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TextField("例：ニコカラ", text: $draft)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
                        .onSubmit(submit)
                        .onChange(of: draft) { value in
                            problem = nil
                            if value.count > 80 { draft = String(value.prefix(80)) }
                        }
                        .fieldStyle()
                        .accessibilityLabel("曲名から消す語句")
                    HelpMark(title: "曲名から消す語句", open: $showsHelp)
                    Button(action: submit) { Text("追加").popupAnchor(anchor) }
                        .buttonStyle(SmallButtonStyle(kind: .main))
                        .disabled(word.isEmpty || busy)
                }
                if showsHelp { HelpText(text: "入力した語句と完全に一致する部分だけを消します。大文字と小文字は区別しません。括弧は、左と右を1つずつ追加してください。200語まで追加できます。") }
                if let problem { Note(problem, warning: true) } else if hits > 0 { Note("\(hits)曲の名前が変わります。") }
            }
            FlowLayout(spacing: 8) {
                ForEach(words, id: \.self) { word in
                    HStack(spacing: 0) {
                        Text(word).font(.system(size: 14)).foregroundStyle(Theme.text)
                        Button { save(words.filter { $0 != word }, applyExisting: false) } label: {
                            Image(systemName: "xmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.popupIcon).frame(width: 40, height: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        .accessibilityLabel("\(word)を外す")
                    }
                    .padding(.leading, 14).frame(minHeight: 40)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Theme.control))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.controlLine, lineWidth: 1))
                }
            }
        }
    }

    private func submit() {
        let word = self.word, hits = self.hits
        guard !word.isEmpty, !busy else { return }
        if words.contains(where: { $0.lowercased() == word.lowercased() }) { problem = "その語句は追加済みです。"; return }
        guard words.count < 200 else { problem = "200語まで追加できます。使わない語句を外してください。"; return }
        guard hits > 0 else { add(word, hits: 0); return }
        Popup.show(from: anchor, width: 290) {
            PopupConfirm(title: "「\(word)」を曲名から消す", message: "\(hits)曲の名前が変わります。元に戻せません。", button: "追加", cancel: { Popup.close() }) { add(word, hits: hits) }
        }
    }

    private func add(_ word: String, hits: Int) {
        draft = ""
        save(words + [word], applyExisting: true) { if hits > 0 { Toast.show("\(hits)曲の名前を変えました。") } }
    }

    private func save(_ next: [String], applyExisting: Bool, done: @escaping @MainActor () -> Void = {}) {
        guard !busy else { return }
        busy = true
        Task {
            await store.applyTitleCleanupWords(next, updatedAt: Int(Date().timeIntervalSince1970 * 1000), bySync: false, applyExisting: applyExisting)
            busy = false
            if words == next { done() }
        }
    }
}

// MARK: サムネイル

/// 画像がない曲の取得と、すべての曲の選び直し。
struct ArtworkPage: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var artwork: ArtworkStore
    @ObservedObject var downloads: DownloadService
    @State private var total = 0
    @State private var missing = 0

    private struct Trigger: Equatable {
        let revision: Int
        let running: Bool
    }

    private var running: Bool { downloads.artworkRefresh?.isRunning == true }

    var body: some View {
        SettingsPage("サムネイル") {
            if let progress = downloads.artworkRefresh, progress.isRunning {
                VStack(alignment: .leading, spacing: 12) {
                    Text(progress.total > 0 ? "\(progress.done) / \(progress.total)曲" : "準備しています…").font(.system(size: 15)).monospacedDigit().foregroundStyle(Theme.text)
                    ProgressView(value: Double(progress.done), total: Double(max(1, progress.total))).tint(Theme.accent)
                    Button("中止") { downloads.cancelArtworkRefresh() }.buttonStyle(SmallButtonStyle(fills: true))
                }
            } else {
                Note("題名のロゴかキャラがはっきり分かる画像を、自動で選びます。")
                RowGroup {
                    ValueRow("画像がない曲", value: missing > 0 ? "\(missing)曲" : "なし") {
                        Button("取得") { run(reselect: false) }.buttonStyle(SmallButtonStyle()).disabled(missing == 0)
                    }
                    ValueRow("すべての曲", value: "\(total)曲") {
                        ConfirmButton(label: "選び直す", title: "すべて選び直す", message: "通信量が多いため、Wi-Fiにつないでから始めてください。", button: "選び直す") { run(reselect: true) }
                            .disabled(total == 0)
                    }
                }
                if let status = downloads.artworkRefresh?.statusMessage, !status.isEmpty { Note(status) }
            }
        }
        .task(id: Trigger(revision: artwork.revision, running: running)) {
            guard !running else { return }
            count()
        }
    }

    private func run(reselect: Bool) {
        downloads.rebuildAllArtwork(entries: store.document?.playlists.flatMap(\.entries) ?? [], mediaDirectory: store.mediaDirectory, reselect: reselect)
    }

    /// 同じ動画・同じファイルは1曲として数える。
    private func count() {
        var seen = Set<String>(), without = 0
        for list in store.document?.playlists ?? [] {
            for entry in list.entries {
                guard let key = entry.type == "local" ? entry.fileName.map({ "local:" + $0 }) : downloads.entryKeys[entry.id], seen.insert(key).inserted else { continue }
                if !artwork.hasKnownImage(for: key), !artwork.knownWithoutFrame(key) { without += 1 }
            }
        }
        total = seen.count
        missing = without
    }
}
