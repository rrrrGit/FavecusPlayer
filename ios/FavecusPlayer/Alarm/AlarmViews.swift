import Combine
import SwiftUI
import UIKit

/// アラームのタブ（保存と設定の間）。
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

/// アラームの一覧。行を押すと編集する。
struct AlarmListView: View {
    @ObservedObject var service: AlarmService
    let catalog: AlarmSongCatalog
    /// 画面確認用：開いてすぐ、編集の画面を出す。
    var startEditing = false
    @State private var editing: AlarmItem?
    @State private var editingIsNew = false
    @State private var songTitles: [String: String] = [:]

    static let weekdayNames = ["日", "月", "火", "水", "木", "金", "土"]

    var body: some View {
        SettingsPage("アラーム") {
            if let notice = service.notice { Note(notice, warning: true) }
            if service.alarms.isEmpty {
                VStack(spacing: 8) {
                    Note("アラームはまだありません。")
                    Button("アラームを追加", action: add).buttonStyle(SmallButtonStyle(kind: .main, fills: true))
                }
            } else {
                RowGroup {
                    ForEach(service.alarms.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }) { row($0) }
                }
            }
            NavigationLink { AlarmTroublePage(service: service) } label: { LinkRow("鳴らないとき") }.buttonStyle(.plain)
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button(action: add) { Image(systemName: "plus").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44) }
                    .accessibilityLabel("アラームを追加")
            }
        }
        .sheet(item: $editing) { item in
            AlarmEditor(item: item, isNew: editingIsNew, catalog: catalog, onSave: save) { Task { await service.remove(id: item.id) } }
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
        .onReceive(catalog.store.$document.dropFirst()) { _ in Task { @MainActor in refreshSongTitles() } }
        .onReceive(keyChanges) { _ in Task { @MainActor in refreshSongTitles() } }
    }

    private func row(_ item: AlarmItem) -> some View {
        HStack(spacing: 12) {
            Button {
                editingIsNew = false
                editing = item
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.timeText(item)).font(.system(size: 32, weight: .light)).monospacedDigit().foregroundStyle(Theme.text)
                    Text(Self.summary(item)).font(.system(size: 13)).foregroundStyle(Theme.muted)
                    Text(Self.soundSummary(item) { songTitles[$0] }).font(.system(size: 13)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                .opacity(item.enabled ? 1 : 0.45)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("アラームを編集します")
            Toggle("\(Self.timeText(item))のアラーム", isOn: Binding(get: { item.enabled }, set: { value in Task { await service.setEnabled(id: item.id, value) } }))
                .labelsHidden().tint(Theme.switchOn)
        }
        .padding(.vertical, 6)
        .rowCard()
    }

    private func add() {
        editingIsNew = true
        editing = AlarmItem(hour: 7, minute: 0)
    }

    private func save(_ item: AlarmItem) {
        Task {
            await service.save(item)
            // 予約できなかったときは、オフのまま理由が出る
            if service.alarms.first(where: { $0.id == item.id })?.enabled == true { Toast.show("\(Self.timeText(item))に鳴らします。") }
        }
    }

    private func refreshSongTitles() { songTitles = catalog.titlesByKey() }

    private var keyChanges: AnyPublisher<Void, Never> {
        guard let downloads = catalog.downloads else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return downloads.$entryKeys.dropFirst().map { _ in () }.eraseToAnyPublisher()
    }

    // MARK: 表示する言葉

    static func timeText(_ item: AlarmItem) -> String { String(format: "%d:%02d", item.hour, item.minute) }

    static func daysText(_ days: Set<Int>) -> String {
        if days.isEmpty { return "1回だけ" }
        if days == Set(1...7) { return "毎日" }
        if days == Set(2...6) { return "平日" }
        if days == Set([1, 7]) { return "土日" }
        return days.sorted().compactMap { weekdayNames.indices.contains($0 - 1) ? weekdayNames[$0 - 1] : nil }.joined(separator: "、")
    }

    static func summary(_ item: AlarmItem) -> String {
        [item.label, daysText(item.weekdays), item.useNotification ? "通知" : ""].filter { !$0.isEmpty }.joined(separator: "、")
    }

    static func soundSummary(_ item: AlarmItem, titleOf: (String) -> String?) -> String {
        if item.randomSound { return "保存した曲からランダム" }
        guard let key = item.sound?.mediaKey else { return "最初から入っている音" }
        return titleOf(key) ?? "曲が見つかりません"
    }
}

/// 1件の編集（時刻・繰り返し・音・名前・鳴らし方）。保存すると、オンになる。
struct AlarmEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var item: AlarmItem
    @State private var showSoundPicker = false
    @State private var showsHelp = false
    let isNew: Bool
    let catalog: AlarmSongCatalog
    let onSave: @MainActor (AlarmItem) -> Void
    let onDelete: @MainActor () -> Void

    init(item: AlarmItem, isNew: Bool, catalog: AlarmSongCatalog, onSave: @escaping @MainActor (AlarmItem) -> Void, onDelete: @escaping @MainActor () -> Void) {
        _item = State(initialValue: item)
        self.isNew = isNew
        self.catalog = catalog
        self.onSave = onSave
        self.onDelete = onDelete
    }

    var body: some View {
        NavigationStack {
            SettingsPage(isNew ? "アラームを追加" : "アラームの編集") {
                wheels
                RowGroup("繰り返し") {
                    weekdays
                    Text(AlarmListView.daysText(item.weekdays)).font(.system(size: 13)).foregroundStyle(Theme.muted).padding(.horizontal, 2)
                }
                RowGroup("音") {
                    // 曲と鳴らす部分を決めたら、この編集の画面に戻る。アラームは「保存」で作られる。
                    Button { showSoundPicker = true } label: { LinkRow(soundText) }.buttonStyle(.plain)
                }
                RowGroup("名前") {
                    TextField("なし", text: $item.label).submitLabel(.done).fieldStyle().accessibilityLabel("名前")
                        .onChange(of: item.label) { if $0.count > 40 { item.label = String($0.prefix(40)) } }
                }
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        SectionLabel(text: "鳴らし方")
                        HelpMark(title: "鳴らし方", open: $showsHelp)
                    }
                    .padding(.horizontal, 2)
                    if showsHelp { HelpText(text: "アラームは、消音や集中モードでも鳴ります（iOS 26以降）。通知は、iPhoneの通知の設定に従い、音は最長29秒で1回だけ鳴ります。") }
                    Chips([(false, "アラーム"), (true, "通知")], value: item.useNotification) { item.useNotification = $0 }
                }
                if !isNew {
                    ConfirmButton(label: "アラームを削除", kind: .danger, fills: true, title: "アラームを削除", message: "\(AlarmListView.timeText(item))のアラームを削除します。元に戻せません。", button: "削除") {
                        onDelete()
                        dismiss()
                    }
                }
            }
            .navigationDestination(isPresented: $showSoundPicker) {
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
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        item.enabled = true
                        onSave(item)
                        dismiss()
                    }
                }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
    }

    /// 時刻は、端末の12時間／24時間の設定に関係なく、0〜23時の24時間表示で選ぶ。
    private var wheels: some View {
        HStack(spacing: 0) {
            Picker("時", selection: $item.hour) { ForEach(0..<24, id: \.self) { Text("\($0)").tag($0) } }
                .pickerStyle(.wheel)
            Text("時").foregroundStyle(Theme.muted)
            Picker("分", selection: $item.minute) { ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)).tag($0) } }
                .pickerStyle(.wheel)
            Text("分").foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 18)
        .frame(height: 190)
        .clipped()
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.row))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.rowBorder, lineWidth: 1))
    }

    private var weekdays: some View {
        HStack(spacing: 0) {
            ForEach(1...7, id: \.self) { day in
                let on = item.weekdays.contains(day), name = AlarmListView.weekdayNames[day - 1]
                if day > 1 { Spacer(minLength: 0) }
                Button {
                    if on { item.weekdays.remove(day) } else { item.weekdays.insert(day) }
                } label: {
                    Text(name).font(.system(size: 15, weight: .medium)).foregroundStyle(on ? Theme.accentText : Theme.text)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(on ? Theme.accent : Theme.control))
                        .overlay(Circle().stroke(on ? Theme.accent : Theme.controlLine, lineWidth: 1))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(name + "曜日")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private var soundText: String {
        let name = AlarmListView.soundSummary(item) { catalog.title(forKey: $0) }
        guard !item.randomSound, let sound = item.sound else { return name }
        return "\(name)（\(AlarmRangeEditor.clock(sound.startSeconds))から\(Int(sound.durationSeconds.rounded()))秒）"
    }
}

/// 「鳴らないとき」：iPhoneの許可と、iPhoneに登録されている予約を確かめて、登録し直す。
struct AlarmTroublePage: View {
    @ObservedObject var service: AlarmService
    @Environment(\.openURL) private var openURL
    @State private var report: AlarmService.DiagnosticReport?
    @State private var permission: AlarmService.Permission?
    @State private var busy = true
    @State private var result: String?

    var body: some View {
        SettingsPage("鳴らないとき") {
            RowGroup("iPhoneの設定") {
                permissionRow("通知", permission?.notification)
                permissionRow("アラーム", permission?.alarm)
                if permission?.notification == .denied || permission?.alarm == .denied {
                    Button("iPhoneの設定を開く") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                        .buttonStyle(SmallButtonStyle(fills: true))
                }
            }
            RowGroup("iPhoneに登録されているアラーム") {
                if let report {
                    ForEach(report.missing) { ValueRow(AlarmListView.timeText($0), value: "登録されていません", warning: true) }
                    ForEach(report.entries) { entry in
                        ValueRow(entry.timeText ?? "時刻がわかりません", value: describe(entry), warning: entry.isOrphan || entry.isMismatched)
                    }
                    if report.unreadable { Note("登録を読み取れないアラームがあります。iPhoneの設定で許可されているか確かめてください。", warning: true) } else if report.entries.isEmpty, report.missing.isEmpty { Note("ありません。") }
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 52)
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Button(busy && report != nil ? "登録し直しています…" : "登録し直す", action: repair).buttonStyle(SmallButtonStyle(fills: true)).disabled(busy)
                if let result { Note(result, warning: true) }
                Note("時刻や曜日が違うもの、消したはずのもの、登録されていないものがあるときは、登録し直すと直ります。")
            }
        }
        .task {
            permission = await service.permission()
            report = await service.inspectOSSchedules()
            busy = false
        }
    }

    private func permissionRow(_ title: String, _ state: AlarmAuthorization?) -> some View {
        let text: String
        switch state {
        case .authorized: text = "許可"
        case .denied: text = "許可されていません"
        case .undecided: text = "最初に使うときに確認します"
        case .unsupported: text = "iOS 26以降で使えます"
        case nil: text = ""
        }
        return ValueRow(title, value: text, warning: state == .denied)
    }

    private func describe(_ entry: AlarmService.DiagnosticEntry) -> String {
        if entry.isOrphan { return "消したはずのもの" }
        if entry.isMismatched { return "時刻か曜日が違います" }
        guard let days = entry.weekdays else { return "" }
        return AlarmListView.daysText(days)
    }

    private func repair() {
        busy = true
        result = nil
        Task {
            let updated = await service.repairOSSchedules()
            report = updated
            busy = false
            if updated.unreadable { result = service.notice ?? "登録し直せたか確かめられませんでした。" } else if updated.issueCount == 0 { Toast.show("アラームを登録し直しました。") } else { result = service.notice ?? "\(updated.issueCount)件を直せませんでした。" }
        }
    }
}
