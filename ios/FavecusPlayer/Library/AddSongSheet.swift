import SwiftUI
import UIKit

/// 曲の追加：Bilibiliの動画URL（またはBV番号）を貼り付けて、このリストの末尾へ加える。
/// 曲名・長さ・サムネイルは、動画の情報（view API）から取得する。取得できなくても、動画IDの名前で追加できる（あとで曲名は変えられる）。
/// 追加は共通JS（add-video）が行う（同じ動画がすでにあれば、追加しない）。曲のファイル（ローカル）は、設定の「ZIPを取り込む」から入れる。
struct AddSongSheet: View {
    @ObservedObject var store: LibraryStore
    let downloads: DownloadService?
    let playlistId: String
    let playlistName: String
    @Binding var isPresented: Bool
    /// 「コピーしたリンクを追加」から開いたとき：貼り付けたリンクが動画ページなら、そのまま追加する。
    var startWithPaste = false
    /// 外部（共有シート／ショートカット等）から渡されたURLやテキスト。
    var initialText: String? = nil
    /// trueのとき、追加先のプレイリストをこの画面で選べる（外部共有から開いたとき）。
    var allowPlaylistSelection = false
    @State private var url = ""
    @State private var selectedPlaylistId = ""
    @State private var showPlaylistPicker = false
    @State private var resolvingLink = false
    @State private var userEditedURL = false
    @State private var working = false
    @State private var message: String?

    static let lastPlaylistDefaultsKey = "lastSharedAddPlaylistId"

    private var playlistChoices: [FlattenedPlaylistChoice] {
        store.document?.flattenedChoices() ?? []
    }

    private var effectivePlaylistId: String {
        allowPlaylistSelection ? selectedPlaylistId : playlistId
    }

    private var canAdd: Bool {
        !working && !resolvingLink && !effectivePlaylistId.isEmpty && !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let choices = allowPlaylistSelection ? playlistChoices : []
        NavigationStack {
            Form {
                Section {
                    if allowPlaylistSelection {
                        if choices.isEmpty {
                            Text("追加先のプレイリストがありません。先にライブラリでプレイリストを作成してください。")
                                .font(.footnote)
                                .foregroundStyle(Theme.warning)
                        } else {
                            let currentName = choices.first(where: { $0.id == selectedPlaylistId })?.name ?? "プレイリストを選択"
                            Button { showPlaylistPicker = true } label: {
                                HStack {
                                    Text("追加先").foregroundStyle(Theme.muted)
                                    Spacer()
                                    Text(currentName).foregroundStyle(Theme.text).lineLimit(1)
                                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        Text("追加先：\(playlistName)").font(.system(size: 13)).foregroundStyle(Theme.muted)
                    }
                    TextField("https://www.bilibili.com/video/BV…", text: Binding(get: { url }, set: { url = $0; userEditedURL = true }))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
                        .onSubmit { add() }
                        .foregroundStyle(Theme.text)
                    if resolvingLink {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("リンクを確認しています…").font(.footnote).foregroundStyle(Theme.muted)
                        }
                    }
                    // 「貼り付け」の専用ボタン（OSの部品）：押したときだけ読むため、「他のAppからペースト」の許可を求められない
                    if startWithPaste {
                        Text("下の「貼り付け」を押すと、コピーしたリンクを、このリストへ追加します。").font(.system(size: 12)).foregroundStyle(Theme.accent)
                    }
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        // Bilibiliアプリの「リンクをコピー」は、題名つきの短縮リンク（b23.tv）のことがある：リンクだけを取り出し、短縮なら動画ページへ置き換える
                        Task {
                            userEditedURL = true
                            url = await ClipboardLink.normalized(text)
                            if startWithPaste, ClipboardLink.firstURL(in: url).map(ClipboardLink.isVideoPage) == true { add() }
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .tint(Theme.accent)
                } header: {
                    SectionLabel(text: "Bilibiliの動画")
                } footer: {
                    Text("動画のURL、またはBV番号を貼り付けます。複数のパートがある動画は、URLの「?p=2」のように、パートを指定できます。\n貼り付けがうまくいかないときは、入力欄を長押しして「ペースト」を選ぶか、iPhoneの「設定」→「FavecusPlayer」→「他のAppからペースト」を「許可」にします。")
                }
                Section {
                    Button {
                        add()
                    } label: {
                        HStack { Spacer(); if working { ProgressView() } else { Label("このリストへ追加", systemImage: "plus") }; Spacer() }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canAdd)
                    .listRowBackground(Color.clear)
                    if let message { Text(message).font(.footnote).foregroundStyle(Theme.warning) }
                }
                Section {
                    Text("ファイル（音楽・動画）を入れるときは、設定 →「ZIPを取り込む」で、Windows版から出力したZIPを選びます。").font(.footnote).foregroundStyle(Theme.muted)
                    Text("Windows版で追加した曲は、同期を有効にしていれば、自動でこのアプリにも届きます。").font(.footnote).foregroundStyle(Theme.muted)
                } header: {
                    SectionLabel(text: "ほかの追加方法")
                }
            }
            .scrollContentBackground(.hidden)
            .listRowBackground(Theme.panel)
            .background(Theme.background)
            .navigationTitle("曲を追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("閉じる") { isPresented = false } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("追加") { add() }
                        .disabled(!canAdd)
                }
            }
            .task(id: initialText) {
                if allowPlaylistSelection {
                    let choices = playlistChoices
                    if selectedPlaylistId.isEmpty || !choices.contains(where: { $0.id == selectedPlaylistId }) {
                        selectedPlaylistId = resolveInitialPlaylistId(in: choices)
                    }
                }
                guard let initialText else { return }
                let trimmed = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                userEditedURL = false
                url = trimmed
                resolvingLink = true
                let normalized = await ClipboardLink.normalized(trimmed)
                resolvingLink = false
                if !userEditedURL { url = normalized }
            }
            .onChange(of: store.document) { _ in
                if allowPlaylistSelection {
                    let choices = playlistChoices
                    if !choices.contains(where: { $0.id == selectedPlaylistId }) {
                        selectedPlaylistId = resolveInitialPlaylistId(in: choices)
                    }
                }
            }
            .sheet(isPresented: $showPlaylistPicker) {
                SinglePlaylistPickerSheet(choices: playlistChoices, selectedId: selectedPlaylistId) { picked in
                    selectedPlaylistId = picked
                }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
    }

    private func resolveInitialPlaylistId(in choices: [FlattenedPlaylistChoice]) -> String {
        if !playlistId.isEmpty, choices.contains(where: { $0.id == playlistId }) { return playlistId }
        if let saved = UserDefaults.standard.string(forKey: Self.lastPlaylistDefaultsKey),
           choices.contains(where: { $0.id == saved }) { return saved }
        if let active = store.document?.activePlaylistId,
           choices.contains(where: { $0.id == active }) { return active }
        return choices.first?.id ?? ""
    }

    /// 入力から動画ID（BV…/av…）を取り出す（追加できた曲との照合用）。
    private static func videoId(of text: String) -> String? {
        text.range(of: #"(BV[0-9A-Za-z]{10}|av[0-9]{1,18})"#, options: .regularExpression).map { String(text[$0]) }
    }

    private func add() {
        let targetPlaylistId = effectivePlaylistId
        let rawText = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working, !resolvingLink, !targetPlaylistId.isEmpty, !rawText.isEmpty else { return }
        working = true
        message = nil
        Task {
            // URL欄へ直接貼り付けた共有文（題名つき・b23.tv短縮リンク）も、PasteButton経由と同じく正規化してから追加する。
            let text = await ClipboardLink.normalized(rawText)
            if text != rawText { url = text }
            var title = "", duration = 0.0, thumbnail: String?
            var note: String?
            if let downloads {
                do {
                    let info = try await downloads.videoInfo(url: text)
                    title = info.title
                    duration = info.duration
                    thumbnail = info.thumbnailURL
                } catch {
                    // 拒否・制限・通信の失敗：回避せず、動画IDの名前で追加して知らせる
                    note = "曲名を取得できなかったため、動画IDの名前で追加しました：\(ErrorText.safe(error))"
                }
            }
            let before = store.document?.playlist(targetPlaylistId)?.entries.count ?? 0
            store.perform(["type": "add-video", "playlistId": targetPlaylistId, "url": text, "title": title, "duration": duration])
            await store.waitUntilIdle()
            let added = (store.document?.playlist(targetPlaylistId)?.entries.count ?? 0) > before
            if added, let list = store.document?.playlist(targetPlaylistId), let lastURL = list.entries.last?.url {
                if allowPlaylistSelection {
                    UserDefaults.standard.set(targetPlaylistId, forKey: Self.lastPlaylistDefaultsKey)
                }
                // 取得した情報は、いま追加した動画のもの（別の端末の同期で末尾が入れ替わっていないこと）を確かめてから使う
                if let note { store.notice = note }
                if Self.videoId(of: text).map { lastURL.contains($0) } == true { await downloads?.fetchThumbnail(forVideoURL: lastURL, thumbnailURL: thumbnail) }
            }
            await downloads?.refreshKeys(entries: store.document?.playlists.flatMap(\.entries) ?? [])
            working = false
            if added {
                isPresented = false
            } else {
                message = store.notice ?? note ?? "追加できませんでした。"
            }
        }
    }
}
