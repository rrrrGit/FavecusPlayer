import Foundation
import Network
import SwiftUI

/// プレイリスト単位の自動オフライン保存設定（端末内専用・同期しない）。
struct AutoDownloadRule: Codable, Equatable {
    /// "audio" または "video"
    var kind: String
    /// 子のプレイリストも含めるか
    var includeChildren: Bool
    /// 動画自動保存時に完全な1枚絵のみの動画は音声のみで保存するか
    var audioForStillVideo: Bool? = nil

    var useAudioForStillVideo: Bool {
        kind == "video" && audioForStillVideo == true
    }

    var normalized: AutoDownloadRule? {
        guard kind == "audio" || kind == "video" else { return nil }
        return AutoDownloadRule(kind: kind, includeChildren: includeChildren, audioForStillVideo: kind == "video" && audioForStillVideo == true ? true : nil)
    }
}

/// 端末内の自動オフライン保存ルール（Application Support/FavecusPlayer/auto-downloads.json）を原子的に保持する。
@MainActor
final class AutoDownloadStore: ObservableObject {
    private struct Document: Codable {
        var version: Int
        var rules: [String: AutoDownloadRule]
    }

    @Published private(set) var rules: [String: AutoDownloadRule] = [:]
    private let fileURL: URL

    init(directory: URL = AtomicJsonFile.defaultDirectory()) {
        fileURL = directory.appendingPathComponent("auto-downloads.json")
        load()
    }

    func rule(for playlistId: String) -> AutoDownloadRule? {
        rules[playlistId]
    }

    func setRule(_ rule: AutoDownloadRule?, for playlistId: String) {
        let prev = rules[playlistId]
        if let clean = rule?.normalized {
            rules[playlistId] = clean
        } else {
            rules.removeValue(forKey: playlistId)
        }
        do {
            try AtomicJsonFile.write(Document(version: 1, rules: rules), to: fileURL)
        } catch {
            if let prev { rules[playlistId] = prev } else { rules.removeValue(forKey: playlistId) }
        }
    }

    @discardableResult
    func prune(validPlaylistIds: Set<String>) -> Bool {
        let before = rules.count
        rules = rules.filter { validPlaylistIds.contains($0.key) }
        guard rules.count != before else { return false }
        try? AtomicJsonFile.write(Document(version: 1, rules: rules), to: fileURL)
        return true
    }

    /// 現在のルールから未保存の Bilibili 曲を (kind, audioForStillVideo) ごとに抽出する。
    func collectPending(
        document: LibraryDocument?,
        isSaved: (EntryItem, String, Bool) -> Bool,
        attempted: Set<String>
    ) -> [(kind: String, audioForStillVideo: Bool, entries: [EntryItem], attemptKeys: [String])] {
        guard let document, !rules.isEmpty else { return [] }
        var buckets: [String: (kind: String, audioForStillVideo: Bool, entries: [EntryItem], attemptKeys: [String], seen: Set<String>)] = [:]

        for (playlistId, rule) in rules.sorted(by: { $0.key < $1.key }) {
            let entries = Self.entries(in: playlistId, includeChildren: rule.includeChildren, document: document)
            let stillAudio = rule.useAudioForStillVideo
            let bucketKey = "\(rule.kind)|\(stillAudio ? 1 : 0)"
            for entry in entries {
                guard entry.type == "bilibili", let url = entry.url, !url.isEmpty else { continue }
                let attemptKey = "\(url)|\(rule.kind)|\(stillAudio ? 1 : 0)"
                if attempted.contains(attemptKey) { continue }
                if isSaved(entry, rule.kind, stillAudio) { continue }
                var bucket = buckets[bucketKey] ?? (rule.kind, stillAudio, [], [], [])
                if bucket.seen.insert(attemptKey).inserted {
                    bucket.entries.append(entry)
                    bucket.attemptKeys.append(attemptKey)
                    buckets[bucketKey] = bucket
                }
            }
        }

        var result: [(kind: String, audioForStillVideo: Bool, entries: [EntryItem], attemptKeys: [String])] = []
        for key in ["audio|0", "video|0", "video|1"] {
            if let bucket = buckets[key], !bucket.entries.isEmpty {
                result.append((kind: bucket.kind, audioForStillVideo: bucket.audioForStillVideo, entries: bucket.entries, attemptKeys: bucket.attemptKeys))
            }
        }
        return result
    }

    static func entries(in playlistId: String, includeChildren: Bool, document: LibraryDocument) -> [EntryItem] {
        guard let root = document.playlist(playlistId) else { return [] }
        if !includeChildren { return root.entries }
        var visited: Set<String> = []
        var out: [EntryItem] = []
        func walk(_ id: String) {
            guard visited.insert(id).inserted, let list = document.playlist(id) else { return }
            out.append(contentsOf: list.entries)
            for childId in list.childIds { walk(childId) }
        }
        walk(playlistId)
        return out
    }

    private func load() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            let doc = try AtomicJsonFile.read(Document.self, from: fileURL)
            guard doc.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            var clean: [String: AutoDownloadRule] = [:]
            for (id, rule) in doc.rules {
                if let valid = rule.normalized { clean[id] = valid }
            }
            rules = clean
        } catch {
            // 破損時は元ファイルを退避して空状態で起動する（他データや保存済みメディアには触れない）
            let broken = fileURL.deletingLastPathComponent().appendingPathComponent("auto-downloads.json.broken-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
            try? fm.moveItem(at: fileURL, to: broken)
            rules = [:]
        }
    }
}

/// Wi-Fi 接続状態の軽量監視（「Wi-Fi接続時のみ保存」がオンのとき、モバイル回線での自動保存発火を防ぐ）。
@MainActor
final class WiFiStatusMonitor {
    private nonisolated(unsafe) let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "dev.favecus.player.wifi-monitor", qos: .utility)
    private(set) var isOnWiFi = false
    private(set) var hasKnownStatus = false
    var onWiFiConnected: (() -> Void)?

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasWiFi = self.isOnWiFi
                self.isOnWiFi = wifi
                self.hasKnownStatus = true
                if wifi && !wasWiFi {
                    self.onWiFiConnected?()
                }
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}

/// プレイリスト単位の自動オフライン保存設定シート。
struct PlaylistAutoDownloadSheet: View {
    let playlistId: String
    let playlistName: String
    @ObservedObject var store: AutoDownloadStore
    let onSaved: (AutoDownloadRule?) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var mode: String
    @State private var includeChildren: Bool
    @State private var audioForStillVideo: Bool

    init(playlistId: String, playlistName: String, store: AutoDownloadStore, onSaved: @escaping (AutoDownloadRule?) -> Void) {
        self.playlistId = playlistId
        self.playlistName = playlistName
        self.store = store
        self.onSaved = onSaved
        let current = store.rule(for: playlistId)
        _mode = State(initialValue: current?.kind ?? "off")
        _includeChildren = State(initialValue: current?.includeChildren ?? false)
        _audioForStillVideo = State(initialValue: current?.kind == "video" ? (current?.audioForStillVideo == true) : DownloadService.defaultAudioForStillVideo)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("自動保存", selection: $mode) {
                        Text("オフ").tag("off")
                        Text("音声を自動保存（m4a）").tag("audio")
                        Text("動画を自動保存（\(DownloadService.preferredHeight)p）").tag("video")
                    }
                    if mode == "video" {
                        Toggle("1枚絵のみの動画は音声のみで保存", isOn: $audioForStillVideo)
                    }
                    Toggle("子のプレイリストも含める", isOn: $includeChildren)
                        .disabled(mode == "off")
                } header: {
                    Text(playlistName.isEmpty ? "プレイリスト" : playlistName)
                } footer: {
                    Text("この端末だけの設定です。アプリ起動時・曲追加時・同期反映時に、未保存のBilibili曲だけを自動で保存します。設定タブの「Wi-Fi接続時のみ保存」と「動画の画質」に従い、オフにしても保存済みのファイルは消えません。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .tint(Theme.accent)
            .navigationTitle("自動オフライン保存")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let next: AutoDownloadRule? = mode == "off" ? nil : AutoDownloadRule(kind: mode, includeChildren: includeChildren, audioForStillVideo: mode == "video" && audioForStillVideo ? true : nil)
                        store.setRule(next, for: playlistId)
                        onSaved(next)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
