import Foundation

/// アラームの追加・変更・削除と、予約の反映。予約→保存の順で行い、保存に失敗したら予約を戻す。
@MainActor
final class AlarmService: ObservableObject {
    @Published private(set) var alarms: [AlarmItem]
    @Published var notice: String?
    private let store: AlarmStore
    private let scheduler: AlarmScheduling
    private let notifications: AlarmScheduling

    private func scheduler(for item: AlarmItem) -> AlarmScheduling {
        item.useNotification ? notifications : scheduler
    }
    /// 音の曲のファイルを探す（メディアキー→ファイル）と、作った音の置き場（Library/Sounds）。どちらかがなければ、既定の音。
    var soundSource: ((String) -> URL?)?
    /// 鳴動画面のタイトル欄に表示する曲名を探す（メディアキー→曲名）。
    var soundTitle: ((String) -> String?)?
    var soundsDirectory: URL? { didSet { soundFormatMigrated = false } }
    private var soundFormatMigrated = false
    /// 「ランダム」の抽選（保存済みの曲から1曲選び、最初の30秒の音にして返す）。曲がなければ nil。
    var randomPicker: (() -> AlarmSound?)?
    var now: () -> Date = { Date() }
    var isLibraryReady: () -> Bool = { true }
    /// 「曲を再生」で起動・処理中のアラームID（resync 中にランダム再抽選で書き換えないため）。
    var pendingPlayAlarmId: (() -> String?)?
    private var resyncing = false
    private var needsResync = false
    private var opChain: Task<Void, Never>?

    init(store: AlarmStore, scheduler: AlarmScheduling, notifications: AlarmScheduling = NotificationAlarmScheduler()) {
        self.notifications = notifications
        self.store = store
        self.scheduler = scheduler
        alarms = store.alarms
        if case .blocked(let message) = store.state { notice = message }
    }

    private func serialize(_ work: @escaping @MainActor () async -> Void) async {
        let previous = opChain
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        opChain = task
        await task.value
    }

    struct DiagnosticEntry: Equatable, Identifiable {
        var id: UUID
        var mode: String
        var state: String
        var timeText: String?
        var weekdays: Set<Int>?
        var matchedAlarmId: UUID?
        var matchedLabel: String?
        var isOrphan: Bool
        var isMismatched: Bool
    }

    struct DiagnosticReport: Equatable {
        var enabledAlarmCount: Int
        var osAlarmKitCount: Int?
        var osNotificationCount: Int?
        var entries: [DiagnosticEntry]

        var orphanCount: Int { entries.filter(\.isOrphan).count }
        var mismatchedCount: Int { entries.filter(\.isMismatched).count }
        var issueCount: Int { entries.filter { $0.isOrphan || $0.isMismatched }.count }
    }

    private func cancelAllModes(ids: [UUID]) async {
        var seen = Set<UUID>()
        for id in ids where seen.insert(id).inserted {
            await scheduler.cancel(id: id)
            await notifications.cancel(id: id)
        }
    }

    /// 追加または更新（同じIDは置き換える）。有効なら予約し、無効なら予約を外す。
    func save(_ input: AlarmItem) async {
        await serialize { await self.performSave(input, rollRandom: true, clearNotice: true) }
    }

    private func performSave(_ input: AlarmItem, rollRandom: Bool, clearNotice: Bool = true) async {
        if case .blocked(let message) = store.state {
            notice = message
            return
        }
        if clearNotice { notice = nil }
        var item = input
        item.sound = item.sound?.normalized()
        guard item.isValid else { notice = AlarmError.invalid.localizedDescription; return }
        if item.randomSound && rollRandom { roll(&item) }
        let previous = alarms.first(where: { $0.id == item.id })
        var oldOSIds: [UUID] = [item.id]
        if let sid = item.scheduledId { oldOSIds.append(sid) }
        if let prev = previous {
            oldOSIds.append(prev.id)
            if let psid = prev.scheduledId { oldOSIds.append(psid) }
        }
        // 旧予約は AlarmKit・通常通知の両方から確実に消去し、残留による設定外時刻の鳴動を防ぐ。
        await cancelAllModes(ids: oldOSIds)
        if item.enabled {
            // 更新・再有効化・再抽選時は新しい OS 予約 UUID を採番して、同 ID のキャンセル/予約競合を防ぐ。
            if previous != nil || item.scheduledId != nil {
                item.scheduledId = UUID()
            } else {
                item.scheduledId = nil
            }
            let songTitle = item.sound.flatMap { soundTitle?($0.mediaKey) }
            do {
                let soundName = await prepareSound(item)
                try await scheduler(for: item).schedule(item, soundName: soundName, songTitle: songTitle)
            } catch {
                // 予約できなかったアラームは、無効のまま保存し、理由を知らせる
                await cancelAllModes(ids: [item.effectiveScheduledId, item.id])
                item.enabled = false
                item.scheduledId = nil
                notice = error.localizedDescription
            }
        } else {
            item.scheduledId = nil
        }
        var next = alarms
        if let index = next.firstIndex(where: { $0.id == item.id }) { next[index] = item } else { next.append(item) }
        do {
            try store.save(next)
            alarms = next
            if item.sound == nil, let url = soundURL(id: item.id) { try? FileManager.default.removeItem(at: url) }
        } catch {
            await cancelAllModes(ids: [item.effectiveScheduledId, item.id])
            // 保存失敗時は以前有効だったアラームの OS 予約を復元する（P0-15）。
            if let prev = previous, prev.enabled {
                let prevTitle = prev.sound.flatMap { soundTitle?($0.mediaKey) }
                let prevSound = soundFileIfReady(prev)
                try? await scheduler(for: prev).schedule(prev, soundName: prevSound, songTitle: prevTitle)
            }
            notice = error.localizedDescription
        }
    }

    func setEnabled(id: UUID, _ enabled: Bool) async {
        await serialize {
            guard var item = self.alarms.first(where: { $0.id == id }) else { return }
            item.enabled = enabled
            await self.performSave(item, rollRandom: enabled)
        }
    }

    func remove(id: UUID) async {
        await serialize { await self.performRemove(id: id) }
    }

    private func performRemove(id: UUID) async {
        if case .blocked(let message) = store.state {
            notice = message
            return
        }
        guard let removed = alarms.first(where: { $0.id == id }) else { return }
        let next = alarms.filter { $0.id != id }
        do { try store.save(next); alarms = next } catch { notice = error.localizedDescription; return }
        await cancelAllModes(ids: [removed.effectiveScheduledId, removed.id])
        if let url = soundURL(id: id) { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: 音

    /// 「ランダム」を抽選し直す（保存済みの曲から1曲。最初の30秒）。次に鳴る時刻を覚え、その時刻を過ぎたあとの起動で、また抽選する。
    private func roll(_ item: inout AlarmItem) {
        item.sound = randomPicker?()
        // 同分境界での即時再抽選を避けるため、現在時刻の60秒先を基準に次回予定を計算する。
        item.rolledFor = item.nextFireDate(after: now().addingTimeInterval(60))
        if item.sound == nil { notice = "ランダムに選べる保存済みの曲がないため、既定の音になります" }
    }

    static func soundFileName(id: UUID) -> String { "alarm-\(id.uuidString).caf" }

    private func soundURL(id: UUID) -> URL? { soundsDirectory?.appendingPathComponent(Self.soundFileName(id: id)) }
    private var formatVersionURL: URL? { soundsDirectory?.appendingPathComponent(".sound-format-version") }

    private func needsSoundFormatMigration() -> Bool {
        if soundFormatMigrated { return false }
        guard let url = formatVersionURL else { return false }
        let saved = (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if saved == String(AlarmSoundMaker.formatVersion) {
            soundFormatMigrated = true
            return false
        }
        return true
    }

    private func markSoundFormatMigrated() {
        guard let dir = soundsDirectory, let url = formatVersionURL else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if (try? Data("\(AlarmSoundMaker.formatVersion)\n".utf8).write(to: url, options: .atomic)) != nil {
            soundFormatMigrated = true
        }
    }

    /// 選んだ曲の範囲から、音のファイルを作り直す。作れなければ（曲の保存がない等）、知らせて既定の音にする。
    private func prepareSound(_ item: AlarmItem) async -> String? {
        guard let sound = item.sound, let target = soundURL(id: item.id) else { return nil }
        guard let source = soundSource?(sound.mediaKey) else {
            notice = "アラームの音の曲が、この端末に保存されていないため、既定の音になります"
            return nil
        }
        do {
            try await AlarmSoundMaker.make(source: source, start: sound.startSeconds, duration: item.useNotification ? min(29, sound.durationSeconds) : sound.durationSeconds, output: target)
            return target.lastPathComponent
        } catch {
            notice = "アラームの音を作れなかったため、既定の音になります（\(error.localizedDescription)）"
            return nil
        }
    }

    private func soundFileIfReady(_ item: AlarmItem) -> String? {
        guard item.sound != nil, let url = soundURL(id: item.id), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url.lastPathComponent
    }

    /// OS 側の予約状態（AlarmKit / 通常通知）とアプリ設定を照合した診断レポートを返す。
    func inspectOSSchedules() async -> DiagnosticReport {
        var result = DiagnosticReport(enabledAlarmCount: 0, osAlarmKitCount: nil, osNotificationCount: nil, entries: [])
        await serialize {
            result = await self.buildDiagnosticReport()
        }
        return result
    }

    /// OS 側の孤児・不一致予約を強制整理し、最新の診断レポートを返す。
    func repairOSSchedules() async -> DiagnosticReport {
        var result = DiagnosticReport(enabledAlarmCount: 0, osAlarmKitCount: nil, osNotificationCount: nil, entries: [])
        await serialize {
            await self.performResync()
            result = await self.buildDiagnosticReport()
        }
        return result
    }

    private func fetchSnapshots(from target: AlarmScheduling, mode: String) async -> [AlarmSnapshot]? {
        if let snaps = await target.scheduledSnapshots() {
            return snaps.map { snap in
                var copy = snap
                if copy.mode.isEmpty { copy.mode = mode }
                return copy
            }
        }
        if let ids = await target.scheduledIDs() {
            return ids.map { AlarmSnapshot(id: $0, state: "scheduled", mode: mode) }
        }
        return nil
    }

    private func buildDiagnosticReport() async -> DiagnosticReport {
        let sysSnaps = await fetchSnapshots(from: scheduler, mode: "alarmKit")
        let notifSnaps = await fetchSnapshots(from: notifications, mode: "notification")
        let enabledAlarmKit = Dictionary(alarms.filter { $0.enabled && !$0.useNotification }.map { ($0.effectiveScheduledId, $0) }, uniquingKeysWith: { first, _ in first })
        let enabledNotif = Dictionary(alarms.filter { $0.enabled && $0.useNotification }.map { ($0.effectiveScheduledId, $0) }, uniquingKeysWith: { first, _ in first })
        var entries: [DiagnosticEntry] = []
        for snap in sysSnaps ?? [] {
            let matched = enabledAlarmKit[snap.id]
            let mismatch = matched.map { !$0.matchesSchedule(hour: snap.hour, minute: snap.minute, weekdays: snap.weekdays) } ?? false
            entries.append(DiagnosticEntry(
                id: snap.id,
                mode: "アラーム",
                state: snap.state,
                timeText: snap.timeText,
                weekdays: snap.weekdays,
                matchedAlarmId: matched?.id,
                matchedLabel: matched.map { $0.label.isEmpty ? AlarmListView.timeText($0) : "\($0.label)（\(AlarmListView.timeText($0))）" },
                isOrphan: matched == nil,
                isMismatched: mismatch
            ))
        }
        for snap in notifSnaps ?? [] {
            let matched = enabledNotif[snap.id]
            let mismatch = matched.map { !$0.matchesSchedule(hour: snap.hour, minute: snap.minute, weekdays: snap.weekdays) } ?? false
            entries.append(DiagnosticEntry(
                id: snap.id,
                mode: "通常通知",
                state: snap.state,
                timeText: snap.timeText,
                weekdays: snap.weekdays,
                matchedAlarmId: matched?.id,
                matchedLabel: matched.map { $0.label.isEmpty ? AlarmListView.timeText($0) : "\($0.label)（\(AlarmListView.timeText($0))）" },
                isOrphan: matched == nil,
                isMismatched: mismatch
            ))
        }
        return DiagnosticReport(
            enabledAlarmCount: alarms.filter(\.enabled).count,
            osAlarmKitCount: sysSnaps?.count,
            osNotificationCount: notifSnaps?.count,
            entries: entries
        )
    }

    /// 起動時：OS側の予約と、保存内容を合わせる。
    /// 1) 孤児・無効・別モード残留・時刻不一致の OS 予約をすべて解除して設定外時刻での鳴動を防ぐ。
    /// 2) 繰り返しなしで予約が消えているものは鳴り済みとして無効にする。
    /// 3) 繰り返しや時刻不一致だった予約は新しい scheduledId で作り直す。
    func resync() async {
        if resyncing { needsResync = true; return }
        resyncing = true
        defer { resyncing = false }
        await serialize {
            repeat {
                self.needsResync = false
                await self.performResync()
            } while self.needsResync
        }
    }

    private func performResync() async {
        // 破損・上位版で保護停止しているときは、OS予約にも .caf にも一切触れない（P0-15）。
        guard store.state == .ready else { return }

        let sysSnaps = await fetchSnapshots(from: scheduler, mode: "alarmKit")
        let notifSnaps = await fetchSnapshots(from: notifications, mode: "notification")

        // 1) OS 側の孤児・無効・別モード残留・時刻不一致を検出して即座に解除する。
        var expectedSys: [UUID: AlarmItem] = [:]
        var expectedNotif: [UUID: AlarmItem] = [:]
        for item in alarms where item.enabled {
            if item.useNotification {
                expectedNotif[item.effectiveScheduledId] = item
            } else {
                expectedSys[item.effectiveScheduledId] = item
            }
        }

        var mismatchedAlarmIds = Set<UUID>()
        var liveSys = Set<UUID>()
        if let sysSnaps {
            for snap in sysSnaps {
                guard let item = expectedSys[snap.id] else {
                    await scheduler.cancel(id: snap.id)
                    continue
                }
                if !item.matchesSchedule(hour: snap.hour, minute: snap.minute, weekdays: snap.weekdays) {
                    await scheduler.cancel(id: snap.id)
                    mismatchedAlarmIds.insert(item.id)
                } else {
                    liveSys.insert(snap.id)
                }
            }
        }
        var liveNotif = Set<UUID>()
        if let notifSnaps {
            for snap in notifSnaps {
                guard let item = expectedNotif[snap.id] else {
                    await notifications.cancel(id: snap.id)
                    continue
                }
                if !item.matchesSchedule(hour: snap.hour, minute: snap.minute, weekdays: snap.weekdays) {
                    await notifications.cancel(id: snap.id)
                    mismatchedAlarmIds.insert(item.id)
                } else {
                    liveNotif.insert(snap.id)
                }
            }
        }

        let regular = alarms.filter { $0.enabled && $0.useNotification }
        guard sysSnaps != nil || notifSnaps != nil || !regular.isEmpty else { return }

        var live = sysSnaps != nil ? liveSys : Set(expectedSys.keys)
        if !regular.isEmpty {
            let complete = await notifications.completeIDs(for: regular)
            if let complete {
                for item in regular {
                    let sid = item.effectiveScheduledId
                    if complete.contains(sid) && !mismatchedAlarmIds.contains(item.id) {
                        live.insert(sid)
                    } else if liveNotif.contains(sid) {
                        // 曜日抜けや余分な通知がある不完全な通常通知も掃除して作り直させる
                        await notifications.cancel(id: sid)
                        mismatchedAlarmIds.insert(item.id)
                    }
                }
            } else if notifSnaps != nil {
                live.formUnion(liveNotif)
            } else {
                live.formUnion(expectedNotif.keys)
            }
        }

        let ready = isLibraryReady()
        let pending = pendingPlayAlarmId?() ?? AlarmPlayRequest.peek()
        var regenerated: Set<UUID> = []

        // 2) 鳴り済みの 1 回限りアラームを無効化（時刻不一致でキャンセルしたものは除外）
        let expiredIds = alarms.filter {
            $0.enabled && $0.weekdays.isEmpty && !live.contains($0.effectiveScheduledId) && !mismatchedAlarmIds.contains($0.id)
        }.map(\.id)
        if !expiredIds.isEmpty {
            let expiredSet = Set(expiredIds)
            var next = alarms
            for index in next.indices where expiredSet.contains(next[index].id) {
                next[index].enabled = false
                next[index].scheduledId = nil
            }
            do {
                try store.save(next)
                alarms = next
                for id in expiredIds {
                    if let url = soundURL(id: id) { try? FileManager.default.removeItem(at: url) }
                }
            } catch {
                notice = "アラームの状態を保存できませんでした：\(error.localizedDescription)"
            }
        }

        // 3) 繰り返しアラームの欠落、および OS 時刻不一致だったアラームを新 scheduledId で再予約する
        var rotatedStoreDirty = false
        var updatedAlarms = alarms
        for index in updatedAlarms.indices {
            let item = updatedAlarms[index]
            let isMissingRepeating = item.enabled && !live.contains(item.effectiveScheduledId) && !item.weekdays.isEmpty
            let isMismatched = item.enabled && mismatchedAlarmIds.contains(item.id)
            guard isMissingRepeating || isMismatched else { continue }
            // ランダム期限切れは直後の再抽選＋再予約へ1回で任せる（二重生成を避ける）
            if ready && item.randomSound && (item.rolledFor ?? .distantPast) <= now() && item.id.uuidString != pending { continue }
            var soundName = soundFileIfReady(item)
            if soundName == nil, item.sound != nil {
                guard ready else { continue }
                soundName = await prepareSound(item)
                if soundName != nil { regenerated.insert(item.id) }
            }
            var rebuilt = item
            let oldSid = item.effectiveScheduledId
            if isMismatched || item.scheduledId != nil {
                rebuilt.scheduledId = UUID()
            }
            do {
                let songTitle = rebuilt.sound.flatMap { soundTitle?($0.mediaKey) }
                try await scheduler(for: rebuilt).schedule(rebuilt, soundName: soundName, songTitle: songTitle)
                if rebuilt.scheduledId != item.scheduledId {
                    await cancelAllModes(ids: [oldSid])
                    updatedAlarms[index] = rebuilt
                    rotatedStoreDirty = true
                }
            } catch {
                notice = error.localizedDescription
            }
        }
        if rotatedStoreDirty {
            do {
                try store.save(updatedAlarms)
                alarms = updatedAlarms
            } catch {
                notice = "アラームの予約IDを更新できませんでした：\(error.localizedDescription)"
            }
        }

        if ready {
            // 4) 「ランダム」：鳴る時刻を過ぎていたら、次の1回の曲を抽選し直す（「曲を再生」で開かれる途中の曲は、変えない）
            for item in alarms where item.enabled && item.randomSound && (item.rolledFor ?? .distantPast) <= now() && item.id.uuidString != pending {
                await performSave(item, rollRandom: true, clearNotice: false)
                regenerated.insert(item.id)
            }
            // 5) 旧版の音声フォーマットで作られた既存アラーム音声を、起動時に1回だけ新フォーマットへ作り直す
            if needsSoundFormatMigration() {
                var allCompleted = true
                for item in alarms where item.enabled && item.sound != nil && !regenerated.contains(item.id) {
                    if item.id.uuidString == pending { allCompleted = false; continue }
                    guard let sound = item.sound, soundFileIfReady(item) != nil, soundSource?(sound.mediaKey) != nil else { continue }
                    if let soundName = await prepareSound(item) {
                        let songTitle = soundTitle?(sound.mediaKey)
                        do {
                            try await scheduler(for: item).schedule(item, soundName: soundName, songTitle: songTitle)
                        } catch {
                            allCompleted = false
                        }
                    } else {
                        allCompleted = false
                    }
                }
                if allCompleted { markSoundFormatMigrated() }
            }
            cleanupOrphanSounds()
        }
    }

    private func cleanupOrphanSounds() {
        guard let dir = soundsDirectory, let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        let activeNames = Set(alarms.filter(\.enabled).compactMap { soundURL(id: $0.id)?.lastPathComponent })
        for name in files where (name.hasPrefix("alarm-") || name.hasPrefix(".tmp-")) && name.hasSuffix(".caf") {
            if !activeNames.contains(name) {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }
}
