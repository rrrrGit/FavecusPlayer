import SwiftUI

/// 移動・追加先のプレイリストを選ぶ（複数選べる。親子の階層を字下げで示す）。複数選択の一括操作・1曲の移動/追加に使う。
struct PlaylistPickerSheet: View {
    @EnvironmentObject private var observer: ServicesObserver
    @Environment(\.dismiss) private var dismiss
    let document: LibraryDocument?
    let services: Services
    let exclude: Set<String>
    let title: String
    let actionLabel: String
    let onPick: ([String]) -> Void
    @State private var selected: Set<String> = []
    @State private var query = ""
    @State private var recentIds: [String] = UserDefaults.standard.stringArray(forKey: Self.recentDefaultsKey) ?? []

    static let recentDefaultsKey = "recentDestinationPlaylistIds"

    private var rows: [FlattenedPlaylistChoice] {
        document?.flattenedChoices() ?? []
    }

    private var filteredRows: [FlattenedPlaylistChoice] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rows }
        let norm = Self.normalize(trimmed)
        let tokens = norm.split(whereSeparator: \.isWhitespace).map(String.init)
        return rows.filter { row in
            let target = Self.normalize(row.name)
            return tokens.allSatisfy { target.contains($0) }
        }
    }

    private var recentChoices: [FlattenedPlaylistChoice] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recentIds.compactMap { id -> FlattenedPlaylistChoice? in
            guard !exclude.contains(id) else { return nil }
            return byId[id]
        }
    }

    private static func normalize(_ value: String) -> String {
        let folded = value.precomposedStringWithCompatibilityMapping.lowercased()
        return folded.applyingTransform(.hiraganaToKatakana, reverse: true) ?? folded
    }

    private static func recordRecent(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let existing = UserDefaults.standard.stringArray(forKey: recentDefaultsKey) ?? []
        var merged: [String] = []
        for id in ids + existing {
            if !merged.contains(id) { merged.append(id) }
            if merged.count >= 5 { break }
        }
        UserDefaults.standard.set(merged, forKey: recentDefaultsKey)
    }

    @ViewBuilder
    private func rowButton(_ row: FlattenedPlaylistChoice, indented: Bool) -> some View {
        let disabled = exclude.contains(row.id)
        let cover = document?.playlist(row.id).flatMap { firstCoverInfo(of: $0, document: document, services: services) }
        Button {
            if selected.contains(row.id) { selected.remove(row.id) } else { selected.insert(row.id) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: selected.contains(row.id) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected.contains(row.id) ? Theme.accent : Theme.faint)
                SquareCover(image: cover?.image, focus: cover?.focus, aspectRatio: 1, placeholderSize: 14)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                Text(row.name).foregroundStyle(disabled ? Theme.faint : Theme.text).lineLimit(1)
                Spacer()
            }
            .padding(.leading, indented ? CGFloat(row.depth) * 18 : 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .listRowBackground(Theme.background)
    }

    var body: some View {
        let _ = observer
        NavigationStack {
            List {
                if !recentChoices.isEmpty {
                    Section {
                        ForEach(recentChoices) { row in
                            rowButton(row, indented: false)
                                .id("recent-" + row.id)
                        }
                    } header: {
                        Text("最近使ったリスト").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.muted)
                    }
                }
                Section {
                    ForEach(filteredRows) { row in
                        rowButton(row, indented: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } header: {
                    if !recentChoices.isEmpty {
                        Text("すべてのプレイリスト").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.muted)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .searchable(text: $query, prompt: "プレイリストを検索")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionLabel) {
                        let picked = rows.map(\.id).filter { selected.contains($0) }
                        Self.recordRecent(picked)
                        recentIds = UserDefaults.standard.stringArray(forKey: Self.recentDefaultsKey) ?? []
                        onPick(picked)
                        dismiss()
                    }.disabled(selected.isEmpty)
                }
            }
        }
        .tint(Theme.accent)
        .presentationDetents([.medium, .large])
    }
}

/// URLをまとめて追加（1行に1つ。最大100件）。Bilibiliの動画だけ。曲名は、1件ずつ取得する（続けて大量の要求を送らない。拒否・制限が出たら、取得は止め、動画IDの名前で追加を続ける）。
struct BulkAddSheet: View {
    @ObservedObject var store: LibraryStore
    let downloads: DownloadService?
    let playlistId: String
    let playlistName: String
    @Binding var isPresented: Bool
    @State private var text = ""
    @State private var working = false
    @State private var progress = ""
    @State private var result: String?
    @State private var runTask: Task<Void, Never>?

    static let maxLinks = 100

    /// 入力から、動画のURLを取り出す（空行・重複は除く。上限を超えた分は含めない）。
    static func links(in text: String) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
            if result.count >= maxLinks { break }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("追加先：\(playlistName)").font(.system(size: 13)).foregroundStyle(Theme.muted)
                    TextEditor(text: $text).frame(minHeight: 160).font(.system(size: 13)).autocorrectionDisabled().textInputAutocapitalization(.never)
                } header: { SectionLabel(text: "Bilibiliの動画のURL（1行に1つ）") }
                footer: { Text("最大\(Self.maxLinks)件。同じ動画がこのリストにすでにあれば、追加しません。BV番号だけでも追加できます。") }
                Section {
                    Button { add() } label: {
                        HStack { Spacer(); if working { ProgressView() } else { Label("まとめて追加", systemImage: "plus") }; Spacer() }
                    }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(working || Self.links(in: text).isEmpty)
                    .listRowBackground(Color.clear)
                    if working { Text(progress).font(.footnote).foregroundStyle(Theme.muted) }
                    if let result { Text(result).font(.footnote).foregroundStyle(Theme.accent) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("URLをまとめて追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if working {
                        Button("中止", role: .destructive) { runTask?.cancel() }
                    } else {
                        Button("閉じる") { isPresented = false }
                    }
                }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(working)
        .onDisappear {
            runTask?.cancel()
            runTask = nil
        }
    }

    private func add() {
        let links = Self.links(in: text)
        guard !links.isEmpty, !working else { return }
        working = true
        result = nil
        runTask = Task {
            defer {
                working = false
                progress = ""
                runTask = nil
            }
            var added = 0, skipped = 0, noTitle = 0, askTitles = downloads != nil
            var cancelled = false
            for (index, rawLink) in links.enumerated() {
                if Task.isCancelled { cancelled = true; break }
                progress = "\(index + 1)/\(links.count)を追加しています…"
                let link = await ClipboardLink.normalized(rawLink)
                if Task.isCancelled { cancelled = true; break }
                var title = "", duration = 0.0
                if askTitles, let downloads {
                    do { let info = try await downloads.videoInfo(url: link); title = info.title; duration = info.duration }
                    catch {
                        if Task.isCancelled { cancelled = true; break }
                        noTitle += 1
                        // 拒否・制限・通信できない状態は、続けて要求を送らない（回避しない）。以降は、動画IDの名前で追加する
                        if (error as? BilibiliError)?.stopBatch == true || (error as? DownloadError)?.isRefusal == true || error is URLError { askTitles = false }
                    }
                }
                if Task.isCancelled { cancelled = true; break }
                let before = store.document?.playlist(playlistId)?.entries.count ?? 0
                store.perform(["type": "add-video", "playlistId": playlistId, "url": link, "title": title, "duration": duration])
                await store.waitUntilIdle()
                if (store.document?.playlist(playlistId)?.entries.count ?? 0) > before { added += 1 } else { skipped += 1 }
                if askTitles && index + 1 < links.count {
                    do { try await Task.sleep(nanoseconds: 1_000_000_000) } // 続けて大量の要求を送らない
                    catch { cancelled = true; break }
                }
            }
            await downloads?.refreshKeys(entries: store.document?.playlists.flatMap(\.entries) ?? [])
            if cancelled {
                result = "中止しました（\(added)曲を追加済み" + (skipped > 0 ? "・追加できなかったもの \(skipped)件" : "") + "）"
            } else {
                result = "\(added)曲を追加しました" + (skipped > 0 ? "（追加できなかったもの \(skipped)件：重複・形式の誤りなど）" : "") + (noTitle > 0 ? "。曲名を取得できなかった \(noTitle)件は、動画IDの名前です" : "")
                if skipped == 0 { text = "" }
            }
        }
    }
}

/// プレイリストの階層移動先（「ホーム直下」または別プレイリスト）を1つ選ぶシート。
struct MovePlaylistSheet: View {
    @EnvironmentObject private var observer: ServicesObserver
    @Environment(\.dismiss) private var dismiss
    let document: LibraryDocument?
    let services: Services
    let playlistId: String
    let currentParentId: String?
    let onMove: (String?) -> Void
    @State private var query = ""

    private var excludedIds: Set<String> {
        guard let document else { return [playlistId] }
        return Set(document.branch(playlistId).map(\.id))
    }

    private var rows: [FlattenedPlaylistChoice] {
        let excluded = excludedIds
        return (document?.flattenedChoices() ?? []).filter { !excluded.contains($0.id) }
    }

    private var filteredRows: [FlattenedPlaylistChoice] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rows }
        let tokens = PlaylistEntryFilter.normalize(trimmed).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return rows }
        return rows.filter { row in
            let target = PlaylistEntryFilter.normalize(row.name)
            return tokens.allSatisfy { target.contains($0) }
        }
    }

    var body: some View {
        let _ = observer
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section {
                        Button {
                            onMove(nil)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "house")
                                    .foregroundStyle(Theme.accent)
                                    .frame(width: 36, height: 36)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.control))
                                Text("ホーム直下（最上位）")
                                    .foregroundStyle(currentParentId == nil ? Theme.accent : Theme.text)
                                Spacer()
                                if currentParentId == nil {
                                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(currentParentId == nil)
                        .listRowBackground(Theme.background)
                    }
                }
                Section {
                    if filteredRows.isEmpty {
                        Text("移動先にできるプレイリストがありません")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .listRowBackground(Theme.background)
                    } else {
                        ForEach(filteredRows) { row in
                            let isCurrent = currentParentId == row.id
                            let cover = document?.playlist(row.id).flatMap { firstCoverInfo(of: $0, document: document, services: services) }
                            Button {
                                onMove(row.id)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    SquareCover(image: cover?.image, focus: cover?.focus, aspectRatio: 1, placeholderSize: 14)
                                        .frame(width: 36, height: 36)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                                    Text(row.name)
                                        .foregroundStyle(isCurrent ? Theme.accent : Theme.text)
                                        .lineLimit(1)
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    }
                                }
                                .padding(.leading, query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? CGFloat(row.depth) * 18 : 0)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isCurrent)
                            .listRowBackground(Theme.background)
                        }
                    }
                } header: {
                    Text("移動先の親プレイリスト").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.muted)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .searchable(text: $query, prompt: "プレイリストを検索")
            .navigationTitle("階層を移動")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
}

/// 曲追加（共有シート等）で追加先プレイリストを1つ検索して選ぶシート。
struct SinglePlaylistPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let choices: [FlattenedPlaylistChoice]
    let selectedId: String
    let onPick: (String) -> Void
    @State private var query = ""
    @State private var recentIds: [String] = UserDefaults.standard.stringArray(forKey: PlaylistPickerSheet.recentDefaultsKey) ?? []

    private var filtered: [FlattenedPlaylistChoice] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return choices }
        let tokens = PlaylistEntryFilter.normalize(trimmed).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return choices }
        return choices.filter { row in
            let target = PlaylistEntryFilter.normalize(row.name)
            return tokens.allSatisfy { target.contains($0) }
        }
    }

    private var recentChoices: [FlattenedPlaylistChoice] {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let byId = Dictionary(choices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recentIds.compactMap { byId[$0] }
    }

    var body: some View {
        NavigationStack {
            List {
                if !recentChoices.isEmpty {
                    Section("最近使ったリスト") {
                        ForEach(recentChoices) { row in
                            rowButton(row, indented: false).id("recent-" + row.id)
                        }
                    }
                }
                Section(recentChoices.isEmpty ? "" : "すべてのプレイリスト") {
                    if filtered.isEmpty {
                        Text("一致するプレイリストがありません")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .listRowBackground(Theme.background)
                    } else {
                        ForEach(filtered) { row in
                            rowButton(row, indented: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .searchable(text: $query, prompt: "プレイリストを検索")
            .navigationTitle("追加先のプレイリスト")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }

    private func rowButton(_ row: FlattenedPlaylistChoice, indented: Bool) -> some View {
        let isSelected = row.id == selectedId
        return Button {
            var merged = [row.id]
            for id in recentIds where !merged.contains(id) && merged.count < 5 { merged.append(id) }
            UserDefaults.standard.set(merged, forKey: PlaylistPickerSheet.recentDefaultsKey)
            onPick(row.id)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Text(row.name)
                    .foregroundStyle(isSelected ? Theme.accent : Theme.text)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .lineLimit(1)
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                }
            }
            .padding(.leading, indented ? CGFloat(row.depth) * 18 : 0)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Theme.background)
    }
}
