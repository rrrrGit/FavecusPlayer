import SwiftUI

// 曲の追加：動画のURL・BV番号を貼り付けて、中身を確かめてから、リストの末尾へ加える。1曲でも、まとめてでも、同じ欄を使う。
// 曲名・長さ・サムネイルは、動画の情報（view API）から取得する。取得できなくても、動画IDの名前で追加できる。
// 追加の規則（URLの解釈・重複）は共通JS（add-video）。

@MainActor
final class AddSongModel: ObservableObject {
    struct Item: Identifiable, Equatable {
        /// 入力した行。
        let id: String
        var url: String
        var title = ""
        var duration = 0.0
        var thumbnail: String?
        /// 短縮リンクを、動画ページのURLへ直した。
        var resolved = false
        /// 動画の情報を取得した。
        var known = false
        /// 追加先のリストに、もうある。
        var present = false
    }

    nonisolated static let maxLinks = 100
    private static let previewCount = 4
    private static let unnamed = "曲名を取得できませんでした。追加はできます（動画IDの名前になります）。"
    private static let interval: TimeInterval = 1 // 続けて大量の要求を送らない

    @Published var text: String
    @Published private(set) var items: [Item] = []
    @Published private(set) var progress: (done: Int, total: Int)?
    @Published private(set) var problem: String?

    private let downloads: DownloadService?
    private let store: LibraryStore
    private var cache: [String: Item] = [:]
    /// 拒否・制限されたら、この画面では、もう要求を送らない（回避しない）。以降は、動画IDの名前で追加する。
    private var refused = false
    /// 通信できないときも、続けて要求を送らない。入力を変えたときと、追加を始めたときに、もう一度だけ試す。
    private var asksInfo = true
    private var lastRequest = Date.distantPast
    private var addTask: Task<Void, Never>?

    init(store: LibraryStore, downloads: DownloadService?, text: String = "") {
        self.store = store
        self.downloads = downloads
        self.text = text
    }

    var pending: [Item] { items.filter { !$0.present } }
    var isAdding: Bool { progress != nil }

    /// 入力から、動画のリンクかBV番号のある行を取り出す（重複は除き、上限まで）。
    nonisolated static func links(in text: String) -> [(line: String, url: String)] {
        var seen = Set<String>(), result: [(line: String, url: String)] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = link(in: line), seen.insert(url).inserted else { continue }
            result.append((line, url))
            if result.count >= maxLinks { break }
        }
        return result
    }

    nonisolated private static func link(in line: String) -> String? {
        if let url = ClipboardLink.firstURL(in: line) { return url.absoluteString }
        guard let (id, part) = videoReference(in: line) else { return nil }
        return "https://www.bilibili.com/video/\(id)/" + (part.map { "?p=\($0)" } ?? "")
    }

    nonisolated static func videoId(of text: String) -> String? { videoReference(in: text)?.id }

    /// 文の中の動画の番号と、その直後に付いたパートの指定（?p=2 など）。
    nonisolated private static func videoReference(in text: String) -> (id: String, part: String?)? {
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|[^0-9A-Za-z])(BV[0-9A-Za-z]{10}|[Aa][Vv][1-9][0-9]{0,17})(?=$|[^0-9A-Za-z])(?:/?\?(?:[^\s#]*&)?p=([0-9]+))?"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let raw = String(text[range]), part = Range(match.range(at: 2), in: text).map { String(text[$0]) }
        return (raw.lowercased().hasPrefix("av") ? "av" + raw.dropFirst(2) : raw, part)
    }

    /// 入力が落ち着いたら、先頭の数件の曲名と、追加先にもうある曲を調べる。
    func check(listId: String) async {
        guard !isAdding else { return }
        problem = nil
        asksInfo = !refused
        let links = Self.links(in: text)
        items = links.map { cache[$0.line] ?? Item(id: $0.line, url: $0.url) }
        guard !links.isEmpty else { return }
        try? await Task.sleep(nanoseconds: 400_000_000)
        if Task.isCancelled || isAdding { return }
        for index in items.indices.prefix(Self.previewCount) {
            guard await resolve(index), !isAdding else { return }
        }
        await markPresent(listId: listId)
        for index in items.indices.prefix(Self.previewCount) where !items[index].present {
            guard !Task.isCancelled, !isAdding, await fetchInfo(index) else { return }
        }
    }

    /// 途中で取り消されたら false。
    private func resolve(_ index: Int, adding: Bool = false) async -> Bool {
        guard items.indices.contains(index), !items[index].resolved else { return !Task.isCancelled }
        let id = items[index].id
        let url = await ClipboardLink.normalized(items[index].url)
        guard !Task.isCancelled, adding || !isAdding, items.indices.contains(index), items[index].id == id else { return false }
        items[index].url = url
        items[index].resolved = true
        cache[id] = items[index]
        return true
    }

    private func fetchInfo(_ index: Int, adding: Bool = false) async -> Bool {
        guard items.indices.contains(index), !items[index].known, let downloads else { return !Task.isCancelled }
        guard asksInfo else {
            problem = Self.unnamed
            return !Task.isCancelled
        }
        let id = items[index].id
        // 先に順番を取ってから待つ（確認と追加が重なっても、間隔を空ける）
        let turn = max(Date(), lastRequest.addingTimeInterval(Self.interval)), wait = turn.timeIntervalSinceNow
        lastRequest = turn
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
        if Task.isCancelled || (!adding && isAdding) { return false }
        do {
            let info = try await downloads.videoInfo(url: items[index].url)
            guard !Task.isCancelled, adding || !isAdding, items.indices.contains(index), items[index].id == id else { return false }
            items[index].title = info.title
            items[index].duration = info.duration
            items[index].thumbnail = info.thumbnailURL
            items[index].known = true
            cache[id] = items[index]
        } catch {
            if Task.isCancelled || (!adding && isAdding) { return false }
            let reply = error as? BilibiliError
            if reply?.stopBatch == true || (error as? DownloadError)?.isRefusal == true { refused = true }
            if refused || reply?.retryable == true || error is URLError { asksInfo = false }
            problem = Self.unnamed
        }
        return true
    }

    private func markPresent(listId: String) async {
        guard let downloads, let entries = store.document?.playlist(listId)?.entries else { return }
        let keys = await downloads.mediaKeys(forURLs: items.map(\.url))
        guard !Task.isCancelled, !isAdding, keys.count == items.count else { return }
        let existing = Set(entries.compactMap { downloads.entryKeys[$0.id] })
        for index in items.indices { items[index].present = keys[index].map(existing.contains) == true }
    }

    func add(to listId: String, finish: @escaping (String) -> Void) {
        guard !isAdding, !pending.isEmpty else { return }
        problem = nil
        asksInfo = !refused
        progress = (0, pending.count)
        addTask = Task {
            let message = await run(listId: listId)
            progress = nil
            addTask = nil
            if let message { finish(message) }
        }
    }

    func cancel() { addTask?.cancel() }

    /// 全部終わったら、知らせの文を返す。追加できないものがあったときは、理由を画面に残して nil を返す。
    private func run(listId: String) async -> String? {
        let targets = items.indices.filter { !items[$0].present }
        var added = 0, unnamed = 0, failed = 0, reason: String?
        for (done, index) in targets.enumerated() {
            progress = (done, targets.count)
            guard await resolve(index, adding: true), await fetchInfo(index, adding: true) else { break }
            let item = items[index]
            let saved = await store.performAsync(["type": "add-video", "playlistId": listId, "url": item.url, "title": item.title, "duration": item.duration])
            if saved {
                added += 1
                if item.title.isEmpty { unnamed += 1 }
                items[index].present = true
                // 取得した情報は、いま追加した動画のもの（別の端末の同期で末尾が入れ替わっていないこと）を確かめてから使う
                if targets.count == 1, let last = store.document?.playlist(listId)?.entries.last?.url, Self.videoId(of: item.url).map({ last.contains($0) }) == true {
                    await downloads?.fetchThumbnail(forVideoURL: last, thumbnailURL: item.thumbnail)
                }
            } else {
                failed += 1
                reason = store.notice ?? reason
                store.notice = nil // 理由は、この画面に出す
            }
            if Task.isCancelled { break }
        }
        await downloads?.refreshKeys(entries: store.document?.playlists.flatMap(\.entries) ?? [])
        if added + failed < targets.count { problem = "中止しました。\(added)曲は追加しました。"; return nil }
        if failed > 0 {
            problem = (added > 0 ? "\(added)曲を追加しました。\(failed)曲は追加できませんでした。" : "追加できませんでした。") + (reason.map { "\n\($0)" } ?? "")
            return nil
        }
        return "\(added)曲を追加しました。" + (unnamed > 0 ? "曲名を取得できなかった\(unnamed)曲は、動画IDの名前です。" : "")
    }
}

/// URLの入力欄・中身の確認・追加のボタン。
private struct AddSongFields: View {
    @ObservedObject var model: AddSongModel
    let listId: String
    let finish: (String) -> Void
    @FocusState private var focused: Bool

    private struct Trigger: Equatable { let text: String; let listId: String }

    var body: some View {
        let pending = model.pending, present = model.items.count - pending.count
        VStack(alignment: .leading, spacing: 8) {
            TextField("動画のURL、またはBV番号", text: $model.text, axis: .vertical)
                .lineLimit(3...6)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($focused)
                .padding(.vertical, 10)
                .fieldStyle()
                .disabled(model.isAdding)
            ForEach(pending.prefix(4)) { item in
                HStack(spacing: 8) {
                    Text(item.title.isEmpty ? (AddSongModel.videoId(of: item.url) ?? item.url) : item.title).font(.system(size: 14, weight: .medium)).foregroundStyle(item.known ? Theme.text : Theme.muted).lineLimit(1)
                    Spacer(minLength: 0)
                    if item.duration > 0 { Text(formatTime(item.duration)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Theme.muted) }
                }
                .frame(minHeight: 28)
            }
            if pending.count > 4 { note("ほか\(pending.count - 4)曲") }
            if present > 0 { note("\(present)曲は、このリストに入っています。") }
            if let problem = model.problem { note(problem, color: Theme.warning) }
            if let progress = model.progress, progress.total > 1 {
                ProgressView(value: Double(progress.done), total: Double(progress.total)).tint(Theme.accent)
                note("\(progress.done)/\(progress.total)曲を追加しました")
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if model.isAdding {
                    ProgressView().controlSize(.small)
                    Button("中止") { model.cancel() }.buttonStyle(SmallButtonStyle())
                } else {
                    // OSの貼り付けボタン：押したときだけ読むため、「他のAppからペースト」の許可を求められない
                    PasteButton(payloadType: String.self) { strings in
                        let pasted = strings.joined(separator: "\n")
                        Task { @MainActor in
                            focused = false
                            model.text = model.text.isEmpty ? pasted : model.text + "\n" + pasted
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .tint(Theme.chipLine)
                    Button(pending.count > 1 ? "\(pending.count)曲を追加" : "追加") { focused = false; model.add(to: listId, finish: finish) }
                        .buttonStyle(SmallButtonStyle(kind: .main))
                        .disabled(pending.isEmpty || listId.isEmpty)
                }
            }
        }
        .task(id: Trigger(text: model.text, listId: listId)) { await model.check(listId: listId) }
    }

    private func note(_ text: String, color: Color = Theme.popupText) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

/// リストの「＋」から出すポップアップ。
struct AddSongForm: View {
    let library: LibraryActions
    let listId: String
    @StateObject private var model: AddSongModel
    @State private var isPresented = true

    init(library: LibraryActions, listId: String) {
        self.library = library
        self.listId = listId
        _model = StateObject(wrappedValue: AddSongModel(store: library.store, downloads: library.services.downloads))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopupTitle("「\(library.store.document?.playlist(listId)?.name ?? "")」に追加")
            AddSongFields(model: model, listId: listId) { message in
                if isPresented { Popup.close { Toast.show(message) } } else { Toast.show(message) }
            }
            .padding(.horizontal, 6)
            PopupDivider()
            PopupItem("ほかのリストから選ぶ", icon: "music.note.list") { library.open(LibrarySheet(.pick(listId: listId))) }
                .disabled(model.isAdding)
        }
        .onAppear { isPresented = true }
        .onChange(of: model.isAdding) { Popup.hold($0) }
        .onDisappear {
            isPresented = false
            model.cancel()
            Popup.hold(false)
        }
    }
}

/// 共有メニューやショートカットから渡されたリンクの追加（追加先を選べる）。
struct SharedAddSheet: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    @StateObject private var model: AddSongModel
    @State private var picked: Set<String>
    @State private var choosing = false
    @Environment(\.dismiss) private var dismiss

    private static let lastPlaylistDefaultsKey = "lastSharedAddPlaylistId"

    init(store: LibraryStore, services: Services, text: String) {
        self.store = store
        self.services = services
        _model = StateObject(wrappedValue: AddSongModel(store: store, downloads: services.downloads, text: text))
        // 前回の追加先。なくなっていれば、いま選んでいるリスト、なければ先頭
        let document = store.document
        let first = [UserDefaults.standard.string(forKey: Self.lastPlaylistDefaultsKey), document?.activePlaylistId, document?.rootPlaylistIds.first]
            .compactMap { $0 }.first { document?.playlist($0) != nil }
        _picked = State(initialValue: Set([first].compactMap { $0 }))
    }

    private var listId: String { picked.first.flatMap { store.document?.playlist($0)?.id } ?? "" }

    var body: some View {
        SheetPage(title: "曲を追加") {
            Button { withAnimation { choosing.toggle() } } label: {
                HStack(spacing: 8) {
                    Text("追加先").foregroundStyle(Theme.text)
                    Spacer(minLength: 8)
                    Text(store.document?.playlist(listId)?.name ?? "選ぶ").foregroundStyle(Theme.muted).lineLimit(1)
                    Image(systemName: choosing ? "chevron.up" : "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.muted)
                }
                .font(.system(size: 15))
                .rowCard()
            }
            .buttonStyle(.plain)
            .disabled(model.isAdding)
            if choosing { PlaylistTree(document: store.document, services: services, picked: $picked, single: true) }
            AddSongFields(model: model, listId: listId) { message in
                UserDefaults.standard.set(listId, forKey: Self.lastPlaylistDefaultsKey)
                RecentLists.add([listId])
                dismiss()
                Toast.show(message)
            }
        }
        .onChange(of: picked) { _ in withAnimation { choosing = false } }
        .interactiveDismissDisabled(model.isAdding)
        .onDisappear { model.cancel() }
        .environmentObject(AppEnvironment.shared.observer)
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
    }
}
