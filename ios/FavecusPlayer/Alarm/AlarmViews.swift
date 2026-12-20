import Combine
import SwiftUI

/// アラームの一覧（設定タブから開く）。追加・編集・有効／無効・削除。
struct AlarmListView: View {
    @ObservedObject var service: AlarmService
    let catalog: AlarmSongCatalog?
    /// 画面確認用：開いてすぐ、編集の画面を出す。
    var startEditing = false
    @State private var editing: AlarmItem?
    @State private var editingIsNew = false
    @State private var pendingDelete: AlarmItem?
    @State private var songTitles: [String: String] = [:]
    @State private var showDiagnostics = false

    static let weekdayNames = ["日", "月", "火", "水", "木", "金", "土"]

    var body: some View {
        List {
            if service.alarms.isEmpty {
                Text("アラームはまだありません").foregroundStyle(Theme.muted)
            }
            ForEach(sorted) { item in
                HStack(spacing: 12) {
                    Button {
                        editingIsNew = false
                        editing = item
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(Self.timeText(item)).font(.system(size: 32, weight: .regular)).monospacedDigit()
                            Text((item.useNotification ? "通常通知 ・ " : "") + Self.summary(item))
                                .font(.footnote).foregroundStyle(Theme.muted)
                            HStack(spacing: 5) {
                                Image(systemName: item.randomSound ? "dice" : (item.sound != nil ? "music.note" : "bell")).imageScale(.small)
                                Text(Self.soundSummary(item) { songTitles[$0] }).lineLimit(1)
                            }
                            .font(.footnote)
                            .foregroundStyle(item.hasSound ? Theme.accent : Theme.muted)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Toggle("有効", isOn: Binding(get: { item.enabled }, set: { value in Task { await service.setEnabled(id: item.id, value) } }))
                        .labelsHidden()
                }
                .opacity(item.enabled ? 1 : 0.5)
                .swipeActions {
                    Button("削除", role: .destructive) { pendingDelete = item }
                }
            }
            if let notice = service.notice {
                Text(notice).font(.footnote).foregroundStyle(Theme.warning)
            }
            Section {
                Button {
                    showDiagnostics = true
                } label: {
                    HStack {
                        Label("OS予約の確認・整理", systemImage: "stethoscope")
                            .foregroundStyle(Theme.text)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.faint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } footer: {
                Text("アラームはiOS 26以降で、消音や集中モードでも鳴ります。通常通知はiPhoneの通知設定に従います。設定していない時刻に鳴る場合は「OS予約の確認・整理」から不要な予約を解除できます。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("アラーム")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.accent)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    editingIsNew = true
                    editing = AlarmItem(hour: 7, minute: 0)
                } label: { Image(systemName: "plus") }
                    .accessibilityLabel("アラームを追加")
            }
        }
        .sheet(item: $editing) { item in
            AlarmEditor(item: item, isNew: editingIsNew, catalog: catalog) { saved in Task { await service.save(saved) } }
        }
        .sheet(isPresented: $showDiagnostics) {
            NavigationStack {
                AlarmDiagnosticsView(service: service)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("閉じる") { showDiagnostics = false }
                        }
                    }
            }
            .tint(Theme.accent)
        }
        .confirmationDialog("このアラームを削除しますか", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
            Button("削除する", role: .destructive) {
                if let target = pendingDelete { Task { await service.remove(id: target.id) } }
                pendingDelete = nil
            }
            Button("キャンセル", role: .cancel) { pendingDelete = nil }
        }
        .task {
            await service.resync()
            refreshSongTitles()
            if startEditing, editing == nil {
                editingIsNew = service.alarms.isEmpty
                editing = service.alarms.first ?? AlarmItem(hour: 7, minute: 0)
            }
        }
        .onAppear { refreshSongTitles() }
        .onChange(of: service.alarms) { _ in refreshSongTitles() }
        .onReceive(documentChanges) { _ in Task { @MainActor in refreshSongTitles() } }
        .onReceive(keyChanges) { _ in Task { @MainActor in refreshSongTitles() } }
    }

    private func refreshSongTitles() {
        songTitles = catalog?.titlesByKey() ?? [:]
    }

    private var documentChanges: AnyPublisher<Void, Never> {
        guard let store = catalog?.store else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return store.$document.dropFirst().map { _ in () }.eraseToAnyPublisher()
    }

    private var keyChanges: AnyPublisher<Void, Never> {
        guard let downloads = catalog?.downloads else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return downloads.$entryKeys.dropFirst().map { _ in () }.eraseToAnyPublisher()
    }

    private var sorted: [AlarmItem] {
        service.alarms.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }
    }

    static func timeText(_ item: AlarmItem) -> String {
        String(format: "%d:%02d", item.hour, item.minute)
    }

    static func summary(_ item: AlarmItem) -> String {
        let days: String
        if item.weekdays.isEmpty { days = "1回だけ" }
        else if item.weekdays.count == 7 { days = "毎日" }
        else { days = item.weekdays.sorted().compactMap { weekdayNames.indices.contains($0 - 1) ? weekdayNames[$0 - 1] : nil }.joined(separator: " ") }
        return item.label.isEmpty ? days : "\(item.label)・\(days)"
    }

    static func soundSummary(_ item: AlarmItem, titleOf: (String) -> String?) -> String {
        if item.randomSound {
            if let key = item.sound?.mediaKey {
                return titleOf(key).map { "ランダム：\($0)" } ?? "ランダム（曲未取得）"
            }
            return "ランダム（既定の音）"
        }
        if let key = item.sound?.mediaKey {
            return titleOf(key) ?? "曲が見つかりません"
        }
        return "既定の音"
    }
}

/// 1件の編集（時刻・曜日・ラベル）。
struct AlarmEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var item: AlarmItem
    @State private var showSoundPicker = false
    let isNew: Bool
    let catalog: AlarmSongCatalog?
    let onSave: (AlarmItem) -> Void

    init(item: AlarmItem, isNew: Bool = false, catalog: AlarmSongCatalog?, onSave: @escaping (AlarmItem) -> Void) {
        self.isNew = isNew
        self.catalog = catalog
        var initial = item
        if isNew { initial.enabled = true }
        _item = State(initialValue: initial)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                // 時刻は、端末の12時間／24時間の設定に関係なく、0〜23時・0〜59分の24時間表示で選ぶ
                HStack(spacing: 0) {
                    Picker("時", selection: $item.hour) {
                        ForEach(0..<24, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .pickerStyle(.wheel)
                    .labelsHidden()
                    Text("時").foregroundStyle(Theme.muted)
                    Picker("分", selection: $item.minute) {
                        ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }
                    .pickerStyle(.wheel)
                    .labelsHidden()
                    Text("分").foregroundStyle(Theme.muted)
                }
                .frame(height: 160)
                .clipped()
                Section("繰り返し") {
                    HStack(spacing: 8) {
                        ForEach(1...7, id: \.self) { day in
                            let on = item.weekdays.contains(day)
                            Button {
                                if on { item.weekdays.remove(day) } else { item.weekdays.insert(day) }
                            } label: {
                                Text(AlarmListView.weekdayNames[day - 1])
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity, minHeight: 40)
                                    .background(on ? Theme.accent : Theme.control, in: Circle())
                                    .foregroundStyle(on ? Theme.accentText : Theme.text)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(AlarmListView.weekdayNames[day - 1] + "曜日")
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    Text("選ばないと、次の1回だけ鳴ります。").font(.footnote).foregroundStyle(Theme.muted)
                }
                if let catalog {
                    Section("音") {
                        // 曲・範囲を決めたら、この編集の画面に戻る（画面全体は閉じない）。アラームは「保存」で作られる。
                        Button { showSoundPicker = true } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("曲と範囲").foregroundStyle(Theme.text)
                                    Text(item.randomSound ? "ランダム（保存済みの曲の最初の30秒）" : Self.soundText(item.sound, catalog)).font(.footnote).foregroundStyle(Theme.muted).lineLimit(2)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Section("鳴らし方") {
                    Picker("方式", selection: $item.useNotification) {
                        Text("アラーム").tag(false)
                        Text("通常通知").tag(true)
                    }.pickerStyle(.segmented)
                    Text(item.useNotification
                         ? "通知・消音・集中モードの設定に従います。音は最長29秒で1回だけ鳴り、停止・曲を再生ボタンはありません。"
                         : "システムのアラームとして鳴ります。").font(.footnote).foregroundStyle(Theme.muted)
                }
                Section("ラベル") {
                    TextField("アラーム", text: $item.label)
                }
                Section {
                    Toggle("アラームを有効にする", isOn: $item.enabled)
                } footer: {
                    Text(item.enabled ? "保存すると設定した時刻で予約されます。" : "オフのまま保存すると予約されません。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(isNew ? "アラームの追加" : "アラームの編集")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showSoundPicker) {
                if let catalog {
                    AlarmSoundPicker(catalog: catalog, current: item.randomSound ? nil : item.sound, randomSelected: item.randomSound, onPick: { picked in
                        item.sound = picked
                        item.randomSound = false
                        item.rolledFor = nil
                        showSoundPicker = false
                    }, onRandom: {
                        item.randomSound = true // 曲は、保存のときに抽選して決まる
                        item.sound = nil
                        showSoundPicker = false
                    })
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(item)
                        dismiss()
                    }
                }
            }
        }
        .tint(Theme.accent)
        .presentationDetents([.large])
    }

    static func soundText(_ sound: AlarmSound?, _ catalog: AlarmSongCatalog) -> String {
        guard let sound else { return "既定の音" }
        let title = catalog.title(forKey: sound.mediaKey) ?? "（曲が見つかりません）"
        return "\(title)・\(AlarmRangeEditor.clock(sound.startSeconds))から\(Int(sound.durationSeconds))秒"
    }
}

/// タブ「アラーム」（保存と設定の間）。
struct AlarmTab: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    @Binding var showPlayer: Bool

    var body: some View {
        NavigationStack {
            AlarmListView(service: AppEnvironment.shared.alarms, catalog: AlarmSongCatalog(store: store, downloads: services.downloads, artwork: services.artwork))
        }
        .miniPlayer(services, showPlayer: $showPlayer)
    }
}

/// OS 側（AlarmKit / 通常通知）に残っているアラーム予約を確認し、不要・不一致な予約を整理する画面。
struct AlarmDiagnosticsView: View {
    @ObservedObject var service: AlarmService
    @State private var report: AlarmService.DiagnosticReport?
    @State private var busy = false
    @State private var statusMessage: String?

    var body: some View {
        List {
            Section("概要") {
                if let report {
                    row("アプリ内で有効なアラーム", "\(report.enabledAlarmCount)件")
                    row("OSのアラーム予約（AlarmKit）", report.osAlarmKitCount.map { "\($0)件" } ?? "取得不可")
                    row("OSの通常通知予約", report.osNotificationCount.map { "\($0)件" } ?? "取得不可")
                    row("不要・時刻不一致の予約", "\(report.issueCount)件", highlight: report.issueCount > 0)
                } else {
                    HStack(spacing: 10) {
                        ProgressView().tint(Theme.accent)
                        Text("OSの予約を確認しています…").foregroundStyle(Theme.muted)
                    }
                }
            }
            Section {
                Button {
                    Task { await runRepair() }
                } label: {
                    HStack {
                        if busy {
                            ProgressView().tint(Theme.accent)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        Text("不要なOS予約を整理して再同期する")
                    }
                }
                .disabled(busy)
                if let statusMessage {
                    Text(statusMessage).font(.footnote).foregroundStyle(Theme.mint)
                }
            } footer: {
                Text("アプリに存在しない・オフにしたはずの予約や、時刻・曜日がずれているOS予約を解除し、有効なアラームだけを正しく予約し直します。")
            }
            if let report, !report.entries.isEmpty {
                Section("OS側の予約一覧（\(report.entries.count)件）") {
                    ForEach(report.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.timeText ?? "時刻不明")
                                    .font(.headline.monospacedDigit())
                                Text(entry.mode)
                                    .font(.caption)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Theme.control, in: Capsule())
                                Spacer()
                                if entry.isOrphan {
                                    Text("不要な残留予約").font(.caption.weight(.semibold)).foregroundStyle(Theme.warning)
                                } else if entry.isMismatched {
                                    Text("時刻/曜日が不一致").font(.caption.weight(.semibold)).foregroundStyle(Theme.warning)
                                } else {
                                    Text("一致").font(.caption).foregroundStyle(Theme.mint)
                                }
                            }
                            Text(entry.matchedLabel ?? "対応する有効アラームなし")
                                .font(.footnote)
                                .foregroundStyle(Theme.muted)
                            Text("状態：\(entry.state) · ID: \(entry.id.uuidString.prefix(8))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Theme.faint)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("OSアラーム予約の診断")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
    }

    private func row(_ title: String, _ value: String, highlight: Bool = false) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundStyle(highlight ? Theme.warning : Theme.muted)
        }
    }

    private func reload() async {
        busy = true
        defer { busy = false }
        report = await service.inspectOSSchedules()
    }

    private func runRepair() async {
        busy = true
        defer { busy = false }
        let updated = await service.repairOSSchedules()
        report = updated
        statusMessage = updated.issueCount == 0
            ? "OS側の予約を整理し、アプリ設定と一致させました。"
            : "再同期を完了しました（残り \(updated.issueCount) 件）。"
    }
}
