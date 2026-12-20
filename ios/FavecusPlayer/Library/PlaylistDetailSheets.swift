import Combine
import SwiftUI

// プレイリスト詳細画面の固定バー・検索フィルター・各種シート・所在修飾子。
// 本体（PlaylistDetailView.swift）から分けたもの（動作は同じ）。

/// スクロール進捗（0〜1）を上部固定バーだけに配信するための軽量トラッカー。
final class HeroScrollTracker: ObservableObject {
    @Published var progress: CGFloat = 0

    @MainActor
    func update(heroTop: CGFloat) {
        let next = min(1, max(0, (-heroTop - 120) / 100))
        if abs(progress - next) > 0.005 || (next == 0 && progress != 0) || (next == 1 && progress != 1) {
            progress = next
        }
    }
}

/// PlaylistDetail 本体が HeroScrollTracker を購読しないように包むボックス。
struct HeroScrollBox {
    let tracker = HeroScrollTracker()
}

/// 上に固定するバー：戻る・（スクロールすると）題名・再生・メニュー（編集中は終わるチェック）。
struct PinnedPlaylistBar<MenuContent: View>: View {
    @ObservedObject var tracker: HeroScrollTracker
    let title: String
    let subtitle: String
    let editing: Bool
    let topInset: CGFloat
    let canPlay: Bool
    let onBack: () -> Void
    let onDoneEdit: () -> Void
    let onPlay: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        let progress = tracker.progress
        HStack(spacing: 10) {
            circle("chevron.left", label: "ひとつ前へ戻る", action: onBack)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1)
                if !subtitle.isEmpty { Text(subtitle).font(.system(size: 10)).foregroundStyle(Theme.mint).lineLimit(1).truncationMode(.head) }
            }
            .opacity(progress)
            Spacer(minLength: 0)
            if editing {
                circle("checkmark", label: "編集を終わる", action: onDoneEdit)
            } else {
                if progress > 0.5 {
                    circle("play.fill", label: "再生", action: onPlay)
                        .disabled(!canPlay)
                }
                menu()
            }
        }
        .padding(.horizontal, 12).padding(.top, topInset + 8).padding(.bottom, 6)
        .background(Theme.background.opacity(progress).ignoresSafeArea(edges: .top))
    }

    private func circle(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(Circle().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// プレイリスト内検索（全角半角・大小・ひらがな/カタカナ同一視、空白区切り AND）。
enum PlaylistEntryFilter {
    static func normalize(_ text: String) -> String {
        let half = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        let kana = half.applyingTransform(.hiraganaToKatakana, reverse: false) ?? half
        return kana.lowercased()
    }

    static func filter(_ entries: [EntryItem], query: String) -> [EntryItem] {
        let tokens = normalize(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return entries }
        return entries.filter { entry in
            var haystack = entry.title
            if let videoId = entry.videoId { haystack += " " + videoId }
            if let part = entry.part { haystack += " p\(part)" }
            if let url = entry.url { haystack += " " + url }
            if let fileName = entry.fileName { haystack += " " + fileName }
            let normalized = normalize(haystack)
            return tokens.allSatisfy { normalized.contains($0) }
        }
    }
}

/// 「この曲があるリスト」の表示の指定。
struct SongPlacesRequest: Identifiable {
    let id: String
    let title: String
    let listId: String
    let places: [SongPlace]
}

/// リンク切れ時に曲名・並び順・所属リスト・再生回数・お気に入りを引き継いでURLだけを差し替えるシート。
struct ReplaceURLSheet: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let playlistId: String
    let entry: EntryItem
    let placeCount: Int
    @Environment(\.dismiss) private var dismiss
    @State private var newURL = ""
    @State private var applyAll = true
    @State private var working = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title.isEmpty ? (entry.videoId ?? "（無題）") : entry.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        Text(entry.url ?? entry.videoId ?? "")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(2)
                    }
                    TextField("https://www.bilibili.com/video/BV…/", text: $newURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.text)
                    if placeCount > 1 {
                        Toggle("同じ動画がある他のリスト（全\(placeCount)箇所）も差し替える", isOn: $applyAll)
                            .font(.system(size: 13))
                            .tint(Theme.accent)
                    }
                } header: {
                    Text("新しい動画URL（またはBV番号）")
                } footer: {
                    Text("曲名・並び順・所属リスト・再生回数・お気に入りを引き継いだまま、動画のURLだけを差し替えます。")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(Theme.warning)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("URLを差し替え")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }.disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(working ? "処理中…" : "差し替える") { submit() }
                        .disabled(working || newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .presentationDetents([.medium, .large])
    }

    private func submit() {
        let trimmed = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !working else { return }
        working = true
        errorMessage = nil
        Task {
            // Bilibili共有文（題名つき・b23.tv短縮リンク）も展開してから共通JSへ渡す（PC版の ExpandShortBilibiliURLs と揃える）。
            let normalized = await ClipboardLink.normalized(trimmed)
            if normalized != trimmed { newURL = normalized }
            var duration: Double?
            var thumbnail: String?
            if let downloads = services.downloads, let info = try? await downloads.videoInfo(url: normalized) {
                if info.duration > 0 { duration = info.duration }
                thumbnail = info.thumbnailURL
            }
            guard let replaced = await store.replaceURL(
                playlistId: playlistId,
                entryId: entry.id,
                url: normalized,
                applyAll: placeCount > 1 ? applyAll : true,
                duration: duration
            ) else {
                errorMessage = store.notice ?? "URLを差し替えできませんでした。"
                store.notice = nil
                working = false
                return
            }
            if let oldKey = replaced.oldKey, let newKey = replaced.newKey, oldKey != newKey {
                await services.player?.counts?.transferKey(from: oldKey, to: newKey)
                if let fav = services.player?.favorites, fav.contains(oldKey) {
                    _ = fav.set(newKey, true)
                    if !replaced.oldStillUsed { _ = fav.set(oldKey, false) }
                }
                if let hist = services.player?.history {
                    let recent = await hist.keys(limit: 500)
                    if recent.contains(oldKey) { await hist.add(key: newKey) }
                }
            }
            await services.downloads?.refreshKeys(entries: store.document?.playlists.flatMap(\.entries) ?? [])
            if let updatedURL = store.document?.playlist(playlistId)?.entries.first(where: { $0.id == entry.id })?.url {
                await services.downloads?.fetchThumbnail(forVideoURL: updatedURL, thumbnailURL: thumbnail)
            }
            working = false
            dismiss()
        }
    }
}

/// 同じ階層のプレイリストをサムネイル付きの一覧から選んで移動するシート。
struct SiblingPlaylistPickerSheet: View {
    @EnvironmentObject private var observer: ServicesObserver
    let document: LibraryDocument
    let services: Services
    let siblings: [PlaylistItem]
    let currentId: String
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [PlaylistItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return siblings }
        let normalizedQuery = Self.normalize(trimmed)
        let tokens = normalizedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        return siblings.filter { list in
            let target = Self.normalize(list.name)
            return tokens.allSatisfy { target.contains($0) }
        }
    }

    private static func normalize(_ value: String) -> String {
        let folded = value.precomposedStringWithCompatibilityMapping.lowercased()
        let katakanaToHiragana = folded.applyingTransform(.hiraganaToKatakana, reverse: true) ?? folded
        return katakanaToHiragana
    }

    var body: some View {
        let _ = observer
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if filtered.isEmpty {
                        Text("一致するプレイリストがありません。")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 28)
                            .listRowBackground(Theme.background)
                            .listRowSeparator(.hidden)
                    } else {
                        ForEach(filtered) { list in
                            let isCurrent = list.id == currentId
                            let covers = coverCollageInfo(of: list, document: document, services: services)
                            Button {
                                onPick(list.id)
                            } label: {
                                HStack(spacing: 12) {
                                    CollageCover(covers: covers, aspectRatio: 1, placeholderSize: 18)
                                        .frame(width: 46, height: 46)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(list.name)
                                            .font(.system(size: 15, weight: isCurrent ? .bold : .semibold))
                                            .foregroundStyle(isCurrent ? Theme.accent : Theme.text)
                                            .lineLimit(2)
                                        PlaylistCount(list: list, document: document)
                                    }
                                    Spacer(minLength: 4)
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(list.id)
                            .listRowBackground(isCurrent ? Color(hex: 0x2A2440) : Theme.panel)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Theme.background)
                .onAppear {
                    proxy.scrollTo(currentId, anchor: .center)
                }
            }
            .searchable(text: $query, prompt: "同じ階層のプレイリストを検索")
            .navigationTitle("同じ階層のプレイリスト")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

/// 現在地（親の経路）と、ほかのリストにもある曲の読み込み・一覧。画面本体の式を大きくしないため分けている。
struct PlaylistLocations: ViewModifier {
    @EnvironmentObject private var observer: ServicesObserver
    let document: LibraryDocument?
    let services: Services
    let player: PlaybackEngine?
    let playlistId: String
    @Binding var parentPath: String
    @Binding var places: [String: [SongPlace]]
    @Binding var request: SongPlacesRequest?
    let open: (SongPlace) -> Void
    /// 画面を閉じきってから移動する（閉じている最中に切り替えると、無視されることがある）。
    @State private var picked: SongPlace?

    private struct Key: Equatable {
        let playlistId: String
        let document: LibraryDocument?
    }

    func body(content: Content) -> some View {
        let _ = observer
        content
            .task(id: Key(playlistId: playlistId, document: document)) {
                guard let player else { return }
                let names = await player.parentNames(playlistId: playlistId)
                let found = await player.songPlaces(playlistId: playlistId)
                if Task.isCancelled { return }
                parentPath = names.joined(separator: " ＞ ")
                places = found
            }
            .sheet(item: $request, onDismiss: {
                guard let place = picked else { return }
                picked = nil
                open(place)
            }) { current in
                NavigationStack {
                    List(current.places, id: \.playlistId) { place in
                        let list = document?.playlist(place.playlistId)
                        let covers = list.map { coverCollageInfo(of: $0, document: document, services: services) } ?? []
                        Button {
                            picked = place
                            request = nil
                        } label: {
                            HStack(spacing: 12) {
                                CollageCover(covers: covers, aspectRatio: 1, placeholderSize: 16)
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(shortPlacePath(place.path)).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                                    if place.playlistId == current.listId { Text("このリスト").font(.system(size: 11)).foregroundStyle(Theme.mint) }
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.panel)
                    }
                    .scrollContentBackground(.hidden)
                    .background(Theme.background)
                    .navigationTitle("この曲があるリスト")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { request = nil } } }
                }
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
            }
    }
}
