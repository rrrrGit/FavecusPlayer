import XCTest
@testable import FavecusPlayer

/// アラームの保存・予約の受け渡し（v0.7.3 Step1）。AlarmKit本体は実機でしか確認できないため、予約は差し替えて確認する。
@MainActor
final class AlarmTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-alarm-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    final class FakeScheduler: AlarmScheduling, @unchecked Sendable {
        var scheduled: [UUID: AlarmItem] = [:]
        var soundNames: [UUID: String?] = [:]
        var songTitles: [UUID: String?] = [:]
        var cancelledIDs: [UUID] = []
        var injectedSnapshots: [UUID: AlarmSnapshot] = [:]
        var failure: AlarmError?
        /// 登録を読み取れない状態。
        var unreadable = false
        var waitBeforeSchedule: (() async -> Void)?
        func requestAuthorization() async -> AlarmAuthorization { failure == nil ? .authorized : .denied }
        func schedule(_ item: AlarmItem, soundName: String?, songTitle: String?) async throws {
            if let waitBeforeSchedule { await waitBeforeSchedule() }
            if let failure { throw failure }
            let key = item.effectiveScheduledId
            scheduled[key] = item
            soundNames[key] = soundName
            songTitles[key] = songTitle
            injectedSnapshots[key] = nil
        }
        func cancel(id: UUID) async {
            cancelledIDs.append(id)
            scheduled[id] = nil
            injectedSnapshots[id] = nil
        }
        func scheduledIDs() async -> Set<UUID>? {
            if unreadable { return nil }
            return Set(scheduled.keys).union(injectedSnapshots.keys)
        }
        func scheduledSnapshots() async -> [AlarmSnapshot]? {
            if unreadable { return nil }
            var snaps = scheduled.map { (key, item) in
                AlarmSnapshot(id: key, state: "scheduled", hour: item.hour, minute: item.minute, weekdays: item.weekdays)
            }
            for (key, snap) in injectedSnapshots where scheduled[key] == nil {
                snaps.append(snap)
            }
            return snaps
        }
        func scheduledItem(forAlarmId id: UUID) -> AlarmItem? {
            scheduled.values.first { $0.id == id }
        }
    }

    private func service(_ scheduler: FakeScheduler) -> AlarmService {
        AlarmService(store: AlarmStore(directory: directory), scheduler: scheduler)
    }

    func testNotificationModeSurvivesRestartAndSwitchingCancelsOtherMode() async throws {
        let system = FakeScheduler(), local = FakeScheduler()
        let sut = AlarmService(store: AlarmStore(directory: directory), scheduler: system, notifications: local)
        var item = AlarmItem(hour: 7, minute: 15)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        legacy["useNotification"] = nil
        XCTAssertFalse(try JSONDecoder().decode(AlarmItem.self, from: JSONSerialization.data(withJSONObject: legacy)).useNotification)
        XCTAssertEqual(NotificationAlarmScheduler.days(item), [0])
        await sut.save(item)
        item.useNotification = true
        item.weekdays = [6, 2]
        XCTAssertEqual(NotificationAlarmScheduler.days(item), [2, 6])
        await sut.save(item)
        let savedNotif = try XCTUnwrap(sut.alarms.first)
        XCTAssertNotNil(savedNotif.scheduledId, "更新時は新しい OS 予約 UUID へローテーションされる")
        XCTAssertTrue(system.scheduled.isEmpty)
        XCTAssertEqual(local.scheduled[savedNotif.effectiveScheduledId], savedNotif)
        XCTAssertEqual(service(system).alarms, [savedNotif])
        local.scheduled.removeAll()
        await sut.resync()
        let rebuiltNotif = try XCTUnwrap(sut.alarms.first)
        XCTAssertEqual(local.scheduled[rebuiltNotif.effectiveScheduledId], rebuiltNotif)
        var backToSystem = rebuiltNotif
        backToSystem.useNotification = false
        await sut.save(backToSystem)
        let savedSystem = try XCTUnwrap(sut.alarms.first)
        XCTAssertTrue(local.scheduled.isEmpty)
        XCTAssertEqual(system.scheduled[savedSystem.effectiveScheduledId], savedSystem)
        XCTAssertNotEqual(savedSystem.effectiveScheduledId, rebuiltNotif.effectiveScheduledId)
    }

    func testSavedAlarmIsScheduledAndSurvivesARestart() async {
        let scheduler = FakeScheduler()
        let first = service(scheduler)
        let item = AlarmItem(hour: 7, minute: 30, weekdays: [2, 3, 4, 5, 6], label: "朝")
        await first.save(item)
        XCTAssertEqual(scheduler.scheduled[item.id]?.hour, 7)
        let second = service(FakeScheduler())
        XCTAssertEqual(second.alarms, [item])
    }

    func testDisablingCancelsTheScheduleButKeepsTheAlarm() async {
        let scheduler = FakeScheduler()
        let sut = service(scheduler)
        let item = AlarmItem(hour: 6, minute: 0)
        await sut.save(item)
        let firstOSId = sut.alarms.first?.effectiveScheduledId
        await sut.setEnabled(id: item.id, false)
        XCTAssertTrue(scheduler.scheduled.isEmpty)
        XCTAssertEqual(sut.alarms.first?.enabled, false)
        await sut.setEnabled(id: item.id, true)
        let secondOSId = sut.alarms.first?.effectiveScheduledId
        XCTAssertNotNil(secondOSId)
        XCTAssertNotEqual(firstOSId, secondOSId, "再有効化時は新しい OS 予約 UUID で予約する")
        XCTAssertNotNil(scheduler.scheduledItem(forAlarmId: item.id))
    }

    func testRemoveDeletesBothTheScheduleAndTheRecord() async {
        let scheduler = FakeScheduler()
        let sut = service(scheduler)
        let item = AlarmItem(hour: 6, minute: 0)
        await sut.save(item)
        await sut.remove(id: item.id)
        XCTAssertTrue(sut.alarms.isEmpty)
        XCTAssertTrue(scheduler.scheduled.isEmpty)
        XCTAssertTrue(service(FakeScheduler()).alarms.isEmpty)
    }

    func testFailedScheduleIsKeptDisabledWithANotice() async {
        let scheduler = FakeScheduler()
        scheduler.failure = .notAuthorized
        let sut = service(scheduler)
        let item = AlarmItem(hour: 8, minute: 15)
        await sut.save(item)
        XCTAssertEqual(sut.alarms.first?.enabled, false)
        XCTAssertNotNil(sut.notice)
        XCTAssertTrue(scheduler.scheduled.isEmpty)
    }

    func testInvalidAlarmIsRejected() async {
        let scheduler = FakeScheduler()
        let sut = service(scheduler)
        await sut.save(AlarmItem(hour: 24, minute: 0))
        await sut.save(AlarmItem(hour: 7, minute: 0, weekdays: [0]))
        XCTAssertTrue(sut.alarms.isEmpty)
        XCTAssertTrue(scheduler.scheduled.isEmpty)
    }

    func testSoundRangeIsClampedToTheLimit() async {
        let sut = service(FakeScheduler())
        let sound = AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: -5, durationSeconds: 300)
        await sut.save(AlarmItem(hour: 7, minute: 0, sound: sound))
        XCTAssertEqual(sut.alarms.first?.sound, AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 0, durationSeconds: AlarmSound.maxDuration))
        XCTAssertEqual(AlarmSound(mediaKey: "x", startSeconds: 10, durationSeconds: 0).normalized().durationSeconds, AlarmSound.minDuration)
    }

    func testResyncRebuildsRepeatingAlarmsAndRetiresFiredOneShots() async {
        let first = service(FakeScheduler())
        let repeating = AlarmItem(hour: 7, minute: 0, weekdays: [2]), oneShot = AlarmItem(hour: 8, minute: 0), off = AlarmItem(hour: 9, minute: 0, enabled: false)
        await first.save(repeating)
        await first.save(oneShot)
        await first.save(off)
        let fresh = FakeScheduler() // OS側の予約が、すべて消えている状態
        let sut = service(fresh)
        await sut.resync()
        XCTAssertEqual(Set(fresh.scheduled.keys), [repeating.id])
        XCTAssertEqual(sut.alarms.first { $0.id == oneShot.id }?.enabled, false)
        XCTAssertEqual(service(FakeScheduler()).alarms.first { $0.id == oneShot.id }?.enabled, false)
    }

    func testCorruptOrNewerFileIsNeverOverwritten() async throws {
        let file = directory.appendingPathComponent("alarms.json")
        try Data("{ not json".utf8).write(to: file)
        let sut = service(FakeScheduler())
        XCTAssertNotNil(sut.notice)
        await sut.save(AlarmItem(hour: 7, minute: 0))
        XCTAssertEqual(try String(contentsOf: file), "{ not json")
        try Data(#"{"version":99,"alarms":[]}"#.utf8).write(to: file)
        _ = service(FakeScheduler())
        XCTAssertEqual(try String(contentsOf: file), #"{"version":99,"alarms":[]}"#)
    }

    func testNextFireDateForOneShotAndWeekly() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 9, minute: 0))) // 月曜
        let once = try XCTUnwrap(AlarmItem(hour: 7, minute: 30).nextFireDate(after: now, calendar: calendar))
        XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: once), DateComponents(day: 17, hour: 7, minute: 30))
        let weekly = try XCTUnwrap(AlarmItem(hour: 7, minute: 30, weekdays: [2, 4]).nextFireDate(after: now, calendar: calendar)) // 月・水
        XCTAssertEqual(calendar.dateComponents([.day, .hour], from: weekly), DateComponents(day: 18, hour: 7))
        XCTAssertNil(AlarmItem(hour: 7, minute: 30, weekdays: [9]).nextFireDate(after: now, calendar: calendar))
    }

    func testSoundSummaryShowsChosenSongRandomSongAndFallback() {
        let titles = ["bili:BV1aaaaaaaaa:p1": "お気に入りの曲", "local:song.mp3": "ローカル曲"]
        let picked = AlarmItem(hour: 7, minute: 0, sound: AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 0, durationSeconds: 15))
        XCTAssertEqual(AlarmListView.soundSummary(picked) { titles[$0] }, "お気に入りの曲")

        let randomRolled = AlarmItem(hour: 7, minute: 0, sound: AlarmSound(mediaKey: "local:song.mp3", startSeconds: 0, durationSeconds: 30), randomSound: true)
        XCTAssertEqual(AlarmListView.soundSummary(randomRolled) { titles[$0] }, "保存した曲からランダム")

        let randomUnrolled = AlarmItem(hour: 7, minute: 0, sound: nil, randomSound: true)
        XCTAssertEqual(AlarmListView.soundSummary(randomUnrolled) { titles[$0] }, "保存した曲からランダム")

        let randomUnknown = AlarmItem(hour: 7, minute: 0, sound: AlarmSound(mediaKey: "local:missing.mp3", startSeconds: 0, durationSeconds: 30), randomSound: true)
        XCTAssertEqual(AlarmListView.soundSummary(randomUnknown) { titles[$0] }, "保存した曲からランダム")

        let missingSong = AlarmItem(hour: 7, minute: 0, sound: AlarmSound(mediaKey: "local:missing.mp3", startSeconds: 0, durationSeconds: 30))
        XCTAssertEqual(AlarmListView.soundSummary(missingSong) { titles[$0] }, "曲が見つかりません")

        let defaultSound = AlarmItem(hour: 7, minute: 0)
        XCTAssertEqual(AlarmListView.soundSummary(defaultSound) { titles[$0] }, "最初から入っている音")
    }

    func testSummaryNamesTheDays() {
        XCTAssertEqual(AlarmListView.summary(AlarmItem(hour: 7, minute: 0)), "1回だけ")
        XCTAssertEqual(AlarmListView.summary(AlarmItem(hour: 7, minute: 0, weekdays: Set(1...7))), "毎日")
        XCTAssertEqual(AlarmListView.summary(AlarmItem(hour: 7, minute: 0, weekdays: [2, 3, 4, 5, 6], label: "起きる")), "起きる、平日")
        XCTAssertEqual(AlarmListView.summary(AlarmItem(hour: 7, minute: 0, weekdays: [1, 7])), "土日")
        XCTAssertEqual(AlarmListView.summary(AlarmItem(hour: 7, minute: 0, weekdays: [4, 2], useNotification: true)), "月、水、通知")
    }

    func testResyncSkipsRandomRollUntilLibraryReady() async {
        let scheduler = FakeScheduler()
        let sut = service(scheduler)
        var current = Date(timeIntervalSince1970: 1_700_000_000)
        var ready = false
        var rollCount = 0
        sut.now = { current }
        sut.isLibraryReady = { ready }
        sut.randomPicker = {
            rollCount += 1
            return AlarmSound(mediaKey: "local:song.mp3", startSeconds: 0, durationSeconds: 30)
        }
        await sut.save(AlarmItem(hour: 7, minute: 0, weekdays: [2], randomSound: true))
        XCTAssertEqual(rollCount, 1)

        current = current.addingTimeInterval(14 * 86400)
        await sut.resync()
        XCTAssertEqual(rollCount, 1, "ライブラリ読み込み完了前はランダム再抽選しない")

        ready = true
        await sut.resync()
        XCTAssertEqual(rollCount, 2, "ライブラリ読み込み完了後の resync で再抽選する")
    }

    func testSaveAndRemoveAreSerializedAndDisablingDoesNotReRollOrLeaveOldCaf() async throws {
        let scheduler = FakeScheduler()
        var gateContinuation: CheckedContinuation<Void, Never>?
        var enterContinuation: CheckedContinuation<Void, Never>?
        scheduler.waitBeforeSchedule = {
            enterContinuation?.resume()
            enterContinuation = nil
            await withCheckedContinuation { gateContinuation = $0 }
        }
        let sut = service(scheduler)
        sut.soundsDirectory = directory.appendingPathComponent("Sounds", isDirectory: true)
        try FileManager.default.createDirectory(at: sut.soundsDirectory!, withIntermediateDirectories: true)

        // 1) save のスケジュール待機中に remove を呼んでも、削除済みアラームが復活しない
        let raced = AlarmItem(hour: 7, minute: 0, weekdays: [2])
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enterContinuation = cont
            Task { await sut.save(raced) }
        }
        let removeTask = Task { await sut.remove(id: raced.id) }
        await Task.yield()
        scheduler.waitBeforeSchedule = nil
        gateContinuation?.resume()
        gateContinuation = nil
        await removeTask.value
        XCTAssertTrue(sut.alarms.isEmpty, "save 待機中の remove 後に削除済みアラームが復活しない")
        XCTAssertTrue(scheduler.scheduled.isEmpty)

        // 2) setEnabled(false) ではランダム再抽選せず、pendingPlayAlarmId 設定中も resync で再抽選しない
        var current = Date(timeIntervalSince1970: 1_700_000_000)
        var rollCount = 0
        sut.now = { current }
        sut.randomPicker = {
            rollCount += 1
            return AlarmSound(mediaKey: "local:song.mp3", startSeconds: 0, durationSeconds: 30)
        }
        let randomAlarm = AlarmItem(hour: 8, minute: 0, weekdays: [2], randomSound: true)
        await sut.save(randomAlarm)
        XCTAssertEqual(rollCount, 1)
        await sut.setEnabled(id: randomAlarm.id, false)
        XCTAssertEqual(rollCount, 1, "無効化時は再抽選しない")
        await sut.setEnabled(id: randomAlarm.id, true)
        XCTAssertEqual(rollCount, 2)

        current = current.addingTimeInterval(14 * 86400)
        sut.pendingPlayAlarmId = { randomAlarm.id.uuidString }
        await sut.resync()
        XCTAssertEqual(rollCount, 2, "曲を再生の待機中は resync で上書き抽選しない")
        sut.pendingPlayAlarmId = nil

        // 3) 既定の音に戻すと旧 .caf が削除され、前回の notice も消える
        let custom = AlarmItem(hour: 9, minute: 0, sound: AlarmSound(mediaKey: "local:missing.mp3", startSeconds: 0, durationSeconds: 10))
        await sut.save(custom)
        XCTAssertNotNil(sut.notice)
        let oldCaf = sut.soundsDirectory!.appendingPathComponent(AlarmService.soundFileName(id: custom.id))
        try Data("dummy".utf8).write(to: oldCaf)
        var reverted = custom
        reverted.sound = nil
        await sut.save(reverted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldCaf.path), "既定の音に戻すと旧 .caf を削除する")
        XCTAssertNil(sut.notice, "保存成功時は過去の notice を消す")
    }

    func testAlertTitleCombinesLabelAndSongTitle() {
        XCTAssertEqual(AlarmAlertTitle.make(label: "", songTitle: "ココロのカタチとイロとオト"), "ココロのカタチとイロとオト")
        XCTAssertEqual(AlarmAlertTitle.make(label: "朝", songTitle: "ココロのカタチとイロとオト"), "朝・ココロのカタチとイロとオト")
        XCTAssertEqual(AlarmAlertTitle.make(label: "朝", songTitle: nil), "朝")
        XCTAssertEqual(AlarmAlertTitle.make(label: "  ", songTitle: "  "), "アラーム")
    }

    func testSavePassesResolvedSongTitleToScheduler() async {
        let scheduler = FakeScheduler()
        let sut = service(scheduler)
        sut.soundTitle = { key in key == "bili:BV1FLUnBCEgo:p1" ? "ココロのカタチとイロとオト" : nil }
        let item = AlarmItem(hour: 9, minute: 10, label: "", sound: AlarmSound(mediaKey: "bili:BV1FLUnBCEgo:p1", startSeconds: 0, durationSeconds: 30))
        await sut.save(item)
        XCTAssertEqual(scheduler.songTitles[item.id] ?? nil, "ココロのカタチとイロとオト")
    }

    func testResyncCancelsOrphansWrongModeAndRepairsMismatchedSchedules() async throws {
        let system = FakeScheduler(), local = FakeScheduler()
        let sut = AlarmService(store: AlarmStore(directory: directory), scheduler: system, notifications: local)
        let active = AlarmItem(hour: 7, minute: 0, weekdays: [2, 4], label: "朝")
        let disabled = AlarmItem(hour: 8, minute: 0, enabled: false, label: "オフ")
        let oneShot = AlarmItem(hour: 9, minute: 30, weekdays: [], label: "1回")
        await sut.save(active)
        await sut.save(disabled)
        await sut.save(oneShot)

        // 1) アプリに存在しない孤児・無効アラームの残留・別モード側の残留を模擬
        let orphanSysId = UUID()
        let orphanNotifId = UUID()
        system.injectedSnapshots[orphanSysId] = AlarmSnapshot(id: orphanSysId, state: "scheduled", hour: 3, minute: 15, weekdays: [], mode: "alarmKit")
        system.injectedSnapshots[disabled.id] = AlarmSnapshot(id: disabled.id, state: "scheduled", hour: 8, minute: 0, weekdays: [], mode: "alarmKit")
        local.injectedSnapshots[orphanNotifId] = AlarmSnapshot(id: orphanNotifId, state: "pending(1)", hour: 4, minute: 45, weekdays: [], mode: "notification")
        local.injectedSnapshots[active.id] = AlarmSnapshot(id: active.id, state: "pending(2)", hour: 7, minute: 0, weekdays: [2, 4], mode: "notification")

        // 2) 1回限りアラームの OS 側が古い誤時刻（6:00）になっている状態を模擬
        system.scheduled[oneShot.id] = nil
        system.injectedSnapshots[oneShot.id] = AlarmSnapshot(id: oneShot.id, state: "scheduled", hour: 6, minute: 0, weekdays: [], mode: "alarmKit")

        let before = await sut.inspectOSSchedules()
        XCTAssertEqual(before.orphanCount, 4)
        XCTAssertEqual(before.mismatchedCount, 1)
        XCTAssertTrue(before.missing.isEmpty)

        let after = await sut.repairOSSchedules()
        XCTAssertEqual(after.issueCount, 0, "修復後は孤児・時刻不一致が0件になる")
        XCTAssertNil(system.injectedSnapshots[orphanSysId])
        XCTAssertNil(system.injectedSnapshots[disabled.id])
        XCTAssertNil(local.injectedSnapshots[orphanNotifId])
        XCTAssertNil(local.injectedSnapshots[active.id])

        // 誤時刻だった1回限りアラームは無効化されず、新しい UUID で正しい 9:30 に再予約される
        let repairedOneShot = try XCTUnwrap(sut.alarms.first { $0.id == oneShot.id })
        XCTAssertTrue(repairedOneShot.enabled)
        XCTAssertNotEqual(repairedOneShot.effectiveScheduledId, oneShot.id)
        XCTAssertEqual(system.scheduled[repairedOneShot.effectiveScheduledId]?.hour, 9)
        XCTAssertEqual(system.scheduled[repairedOneShot.effectiveScheduledId]?.minute, 30)
    }

    func testReportIgnoresFinishedOneTimeAlarmsAndTellsWhenSchedulesCannotBeRead() async throws {
        let system = FakeScheduler(), local = FakeScheduler()
        let sut = AlarmService(store: AlarmStore(directory: directory), scheduler: system, notifications: local)
        let weekly = AlarmItem(hour: 7, minute: 0, weekdays: [2], label: "毎週")
        let once = AlarmItem(hour: 9, minute: 0, weekdays: [], label: "1回")
        await sut.save(weekly)
        await sut.save(once)
        system.scheduled = [:]
        let lost = await sut.inspectOSSchedules()
        XCTAssertEqual(lost.missing.map(\.id), [weekly.id], "1回だけのアラームは、鳴り終わると登録が消える")
        XCTAssertFalse(lost.unreadable)
        system.unreadable = true
        let unknown = await sut.inspectOSSchedules()
        XCTAssertTrue(unknown.unreadable, "読み取れないときは「ありません」と言わない")
        XCTAssertTrue(unknown.missing.isEmpty)
    }

    func testBlockedStoreNeverDeletesAlarmSoundsOrSchedulesDuringResync() async throws {
        let file = directory.appendingPathComponent("alarms.json")
        try Data("{ broken".utf8).write(to: file)
        let soundsDir = directory.appendingPathComponent("Sounds", isDirectory: true)
        try FileManager.default.createDirectory(at: soundsDir, withIntermediateDirectories: true)
        let existingCaf = soundsDir.appendingPathComponent("alarm-\(UUID().uuidString).caf")
        try Data("keep-me".utf8).write(to: existingCaf)

        let scheduler = FakeScheduler()
        let existingOSId = UUID()
        scheduler.injectedSnapshots[existingOSId] = AlarmSnapshot(id: existingOSId, state: "scheduled", hour: 7, minute: 0, weekdays: [2])

        let sut = AlarmService(store: AlarmStore(directory: directory), scheduler: scheduler)
        sut.soundsDirectory = soundsDir
        await sut.resync()

        XCTAssertTrue(FileManager.default.fileExists(atPath: existingCaf.path), "blocked 状態で既存 .caf を削除しない")
        XCTAssertNotNil(scheduler.injectedSnapshots[existingOSId], "blocked 状態で OS 予約を消さない")
    }
}

/// 「曲を再生」ボタンからの再生の依頼（v0.7.3 Step4）。
final class AlarmPlayRequestTests: XCTestCase {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "favecus-alarm-request-\(UUID().uuidString)")! }

    func testRequestIsTakenOnceAndThenGone() {
        let store = defaults()
        AlarmPlayRequest.set("abc", defaults: store)
        XCTAssertEqual(AlarmPlayRequest.take(defaults: store), "abc")
        XCTAssertNil(AlarmPlayRequest.take(defaults: store))
    }

    func testStaleRequestIsIgnoredAndCleared() {
        let store = defaults()
        let past = Date(timeIntervalSinceNow: -(AlarmPlayRequest.lifetime + 5))
        AlarmPlayRequest.set("old", now: past, defaults: store)
        XCTAssertNil(AlarmPlayRequest.take(defaults: store))
        XCTAssertNil(AlarmPlayRequest.take(defaults: store))
    }
}
