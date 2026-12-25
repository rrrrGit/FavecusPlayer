import Foundation
import UserNotifications
#if canImport(AlarmKit)
import ActivityKit
import AlarmKit
import AppIntents
import SwiftUI
#endif

enum AlarmAuthorization: Equatable { case authorized, denied, undecided, unsupported }

struct AlarmSnapshot: Equatable {
    var id: UUID
    var state: String
    var hour: Int?
    var minute: Int?
    var weekdays: Set<Int>?
    var mode: String

    init(id: UUID, state: String, hour: Int? = nil, minute: Int? = nil, weekdays: Set<Int>? = nil, mode: String = "alarmKit") {
        self.id = id
        self.state = state
        self.hour = hour
        self.minute = minute
        self.weekdays = weekdays
        self.mode = mode
    }

    /// OS 側に時刻情報があるときに `H:mm` 形式で返す。
    var timeText: String? {
        guard let hour, let minute else { return nil }
        return String(format: "%d:%02d", hour, minute)
    }
}

/// AlarmKitの鳴動画面（時刻の上のタイトル欄）に表示する文字列を組み立てる。
enum AlarmAlertTitle {
    static func make(label: String, songTitle: String?) -> String {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSong = (songTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanLabel.isEmpty && !cleanSong.isEmpty { return "\(cleanLabel)・\(cleanSong)" }
        if !cleanSong.isEmpty { return cleanSong }
        if !cleanLabel.isEmpty { return cleanLabel }
        return "アラーム"
    }
}

/// 端末のアラーム予約。実体はAlarmKit（iOS 26以降）。テストでは差し替える。
protocol AlarmScheduling {
    /// まだ決まっていないときは、許可を求める画面を出す。
    func requestAuthorization() async -> AlarmAuthorization
    /// 今の許可を読むだけ（確かめられないときは nil）。
    func currentAuthorization() async -> AlarmAuthorization?
    /// soundName：アラームの音のファイル名（Library/Sounds にあるもの）。nil なら既定の音。songTitle：鳴動画面のタイトル欄に出す曲名。
    func schedule(_ item: AlarmItem, soundName: String?, songTitle: String?) async throws
    func cancel(id: UUID) async
    /// OS側に予約が残っているアラームのID（取得できないときは nil）。
    func scheduledIDs() async -> Set<UUID>?
    func completeIDs(for items: [AlarmItem]) async -> Set<UUID>?
    /// 稼働履歴用：OS側にあるアラームのIDと状態（取得できないときは nil）。
    func scheduledSnapshots() async -> [AlarmSnapshot]?
}

extension AlarmScheduling {
    func currentAuthorization() async -> AlarmAuthorization? { nil }
    func completeIDs(for items: [AlarmItem]) async -> Set<UUID>? { await scheduledIDs() }
    func scheduledSnapshots() async -> [AlarmSnapshot]? { nil }
}

/// iOS 26未満、またはAlarmKitのない環境。
struct UnsupportedAlarmScheduler: AlarmScheduling {
    func requestAuthorization() async -> AlarmAuthorization { .unsupported }
    func currentAuthorization() async -> AlarmAuthorization? { .unsupported }
    func schedule(_ item: AlarmItem, soundName: String?, songTitle: String?) async throws { throw AlarmError.unsupported }
    func cancel(id: UUID) async {}
    func scheduledIDs() async -> Set<UUID>? { nil }
}

enum AlarmSchedulers {
    static func make() -> AlarmScheduling {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) { return AlarmKitScheduler() }
        #endif
        return UnsupportedAlarmScheduler()
    }
}

#if canImport(AlarmKit)
struct FavecusAlarmMetadata: AlarmMetadata {}

/// アラームの「曲を再生」ボタン：アプリを開き、アラームの曲の全体を再生する（実際の再生は、アプリが開いたあとに AlarmPlayRequest から行う）。
@available(iOS 26.0, *)
struct PlayAlarmSongIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "曲を再生"
    static var openAppWhenRun: Bool = true

    @Parameter(title: "アラームのID") var alarmID: String

    init() {}
    init(alarmID: String) { self.alarmID = alarmID }

    func perform() async throws -> some IntentResult {
        AlarmPlayRequest.set(alarmID)
        return .result()
    }
}

@available(iOS 26.0, *)
struct AlarmKitScheduler: AlarmScheduling {
    func currentAuthorization() async -> AlarmAuthorization? {
        switch AlarmManager.shared.authorizationState {
        case .authorized: return .authorized
        case .denied: return .denied
        default: return .undecided
        }
    }

    func requestAuthorization() async -> AlarmAuthorization {
        let manager = AlarmManager.shared
        switch manager.authorizationState {
        case .authorized: return .authorized
        case .denied: return .denied
        default:
            return (try? await manager.requestAuthorization()) == .authorized ? .authorized : .denied
        }
    }

    func schedule(_ item: AlarmItem, soundName: String?, songTitle: String?) async throws {
        guard item.isValid else { throw AlarmError.invalid }
        guard await requestAuthorization() == .authorized else { throw AlarmError.notAuthorized }
        let time = Alarm.Schedule.Relative.Time(hour: item.hour, minute: item.minute)
        let repeats: Alarm.Schedule.Relative.Recurrence = item.weekdays.isEmpty ? .never : .weekly(Self.weekdays(item.weekdays))
        let schedule = Alarm.Schedule.relative(.init(time: time, repeats: repeats))
        let title = AlarmAlertTitle.make(label: item.label, songTitle: songTitle)
        let stop = AlarmButton(text: "停止", textColor: .white, systemImageName: "stop.circle")
        // 曲を選んだアラームだけ、「曲を再生」ボタンを出す（押すと、アラームを止めてアプリを開き、曲の全体を再生する）
        let hasSong = item.sound != nil
        let alert = AlarmPresentation.Alert(title: LocalizedStringResource(stringLiteral: title), stopButton: stop,
                                            secondaryButton: hasSong ? AlarmButton(text: "曲を再生", textColor: .white, systemImageName: "play.fill") : nil,
                                            secondaryButtonBehavior: hasSong ? .custom : nil)
        let attributes = AlarmAttributes(presentation: AlarmPresentation(alert: alert), metadata: FavecusAlarmMetadata(), tintColor: .indigo)
        let configuration = AlarmManager.AlarmConfiguration.alarm(schedule: schedule, attributes: attributes, secondaryIntent: hasSong ? PlayAlarmSongIntent(alarmID: item.id.uuidString) : nil, sound: soundName.map { AlertConfiguration.AlertSound.named($0) } ?? .default)
        // OS 側の予約IDは item.effectiveScheduledId を使う（PlayAlarmSongIntent は論理 ID の item.id を維持）。
        let targetId = item.effectiveScheduledId
        try? AlarmManager.shared.stop(id: targetId)
        try? AlarmManager.shared.cancel(id: targetId)
        _ = try await AlarmManager.shared.schedule(id: targetId, configuration: configuration)
    }

    func cancel(id: UUID) async {
        // 鳴動中・スヌーズ中・カウントダウン中も含めて確実に止めてから削除する。
        try? AlarmManager.shared.stop(id: id)
        try? AlarmManager.shared.cancel(id: id)
    }

    func scheduledIDs() async -> Set<UUID>? {
        guard let alarms = try? AlarmManager.shared.alarms else { return nil }
        return Set(alarms.map { $0.id })
    }

    func scheduledSnapshots() async -> [AlarmSnapshot]? {
        guard let alarms = try? AlarmManager.shared.alarms else { return nil }
        return alarms.map { alarm in
            var hour: Int?
            var minute: Int?
            var days: Set<Int>?
            if case .relative(let relative) = alarm.schedule {
                hour = relative.time.hour
                minute = relative.time.minute
                switch relative.repeats {
                case .never:
                    days = []
                case .weekly(let list):
                    days = Set(list.compactMap(Self.weekdayNumber))
                @unknown default:
                    days = nil
                }
            }
            return AlarmSnapshot(
                id: alarm.id,
                state: String(describing: alarm.state),
                hour: hour,
                minute: minute,
                weekdays: days,
                mode: "alarmKit"
            )
        }
    }

    static func weekdays(_ numbers: Set<Int>) -> [Locale.Weekday] {
        let all: [Int: Locale.Weekday] = [1: .sunday, 2: .monday, 3: .tuesday, 4: .wednesday, 5: .thursday, 6: .friday, 7: .saturday]
        return numbers.sorted().compactMap { all[$0] }
    }

    static func weekdayNumber(_ day: Locale.Weekday) -> Int? {
        switch day {
        case .sunday: return 1
        case .monday: return 2
        case .tuesday: return 3
        case .wednesday: return 4
        case .thursday: return 5
        case .friday: return 6
        case .saturday: return 7
        @unknown default: return nil
        }
    }
}
#endif

/// 1回限りは1件、繰り返しは曜日ごとに1件。アプリ内の別の通知には触れない。
struct NotificationAlarmScheduler: AlarmScheduling {
    private let center = UNUserNotificationCenter.current()

    static func identifier(_ id: UUID, day: Int) -> String {
        "favecus.alarm.\(id.uuidString).\(day)"
    }

    static func days(_ item: AlarmItem) -> [Int] {
        item.weekdays.isEmpty ? [0] : item.weekdays.sorted()
    }

    func currentAuthorization() async -> AlarmAuthorization? {
        switch await center.notificationSettings().authorizationStatus {
        case .denied: return .denied
        case .notDetermined: return .undecided
        default: return .authorized
        }
    }

    func requestAuthorization() async -> AlarmAuthorization {
        do { return try await center.requestAuthorization(options: [.alert, .sound]) ? .authorized : .denied }
        catch { return .denied }
    }

    func schedule(_ item: AlarmItem, soundName: String?, songTitle: String?) async throws {
        guard item.isValid else { throw AlarmError.invalid }
        guard await requestAuthorization() == .authorized else {
            throw AlarmError.sound("通知が許可されていません。iPhoneの設定で、FavecusPlayerの通知を許可してください。")
        }
        let targetId = item.effectiveScheduledId
        let content = UNMutableNotificationContent()
        content.title = AlarmAlertTitle.make(label: item.label, songTitle: songTitle)
        content.sound = soundName.map { UNNotificationSound(named: UNNotificationSoundName(rawValue: $0)) } ?? .default
        content.interruptionLevel = .active
        await cancel(id: targetId)
        do {
            let gregorian = Calendar(identifier: .gregorian)
            for day in Self.days(item) {
                var parts = DateComponents(calendar: gregorian, timeZone: .current, hour: item.hour, minute: item.minute, second: 0)
                if day != 0 { parts.weekday = day }
                let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: day != 0)
                let request = UNNotificationRequest(identifier: Self.identifier(targetId, day: day), content: content, trigger: trigger)
                try await center.add(request)
            }
            let complete = await completeIDs(for: [item])
            guard complete?.contains(targetId) == true else {
                throw AlarmError.sound("通知を登録できませんでした。曜日か、アラームの数を減らしてください。")
            }
        } catch {
            await cancel(id: targetId)
            throw error
        }
    }

    func cancel(id: UUID) async {
        let identifiers = (0...7).map { Self.identifier(id, day: $0) }
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        let targetSet = Set(identifiers)
        // UNUserNotificationCenter の削除は非同期で反映されるため、直後の再登録との競合を防ぐ。
        for _ in 0..<10 {
            let remaining = await center.pendingNotificationRequests()
            if !remaining.contains(where: { targetSet.contains($0.identifier) }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    static func parsedIdentifier(_ identifier: String) -> (id: UUID, day: Int)? {
        let parts = identifier.split(separator: ".")
        guard parts.count == 4, parts[0] == "favecus", parts[1] == "alarm",
              let id = UUID(uuidString: String(parts[2])),
              let day = Int(parts[3]), (0...7).contains(day) else { return nil }
        return (id, day)
    }

    func scheduledIDs() async -> Set<UUID>? {
        let requests = await center.pendingNotificationRequests()
        return Set(requests.compactMap { Self.parsedIdentifier($0.identifier)?.id })
    }

    func scheduledSnapshots() async -> [AlarmSnapshot]? {
        let requests = await center.pendingNotificationRequests()
        struct Bucket {
            var hours: Set<Int> = []
            var minutes: Set<Int> = []
            var days: Set<Int> = []
            var hasOneShot = false
            var count = 0
        }
        var grouped: [UUID: Bucket] = [:]
        for request in requests {
            guard let parsed = Self.parsedIdentifier(request.identifier) else { continue }
            var bucket = grouped[parsed.id] ?? Bucket()
            bucket.count += 1
            if parsed.day == 0 {
                bucket.hasOneShot = true
            } else {
                bucket.days.insert(parsed.day)
            }
            if let trigger = request.trigger as? UNCalendarNotificationTrigger {
                if let h = trigger.dateComponents.hour { bucket.hours.insert(h) }
                if let m = trigger.dateComponents.minute { bucket.minutes.insert(m) }
            }
            grouped[parsed.id] = bucket
        }
        return grouped.map { (id, bucket) in
            // 複数時刻の混在や1回限りと曜日の混在があれば nil（不一致扱い）にして自動修復させる
            let consistentTime = bucket.hours.count == 1 && bucket.minutes.count == 1
            let consistentDays = !(bucket.hasOneShot && !bucket.days.isEmpty)
            return AlarmSnapshot(
                id: id,
                state: "pending(\(bucket.count))",
                hour: consistentTime ? bucket.hours.first : nil,
                minute: consistentTime ? bucket.minutes.first : nil,
                weekdays: consistentDays ? bucket.days : nil,
                mode: "notification"
            )
        }
    }

    func completeIDs(for items: [AlarmItem]) async -> Set<UUID>? {
        let requests = await center.pendingNotificationRequests()
        var byIdentifier: [String: UNNotificationRequest] = [:]
        var daysByUUID: [UUID: Set<Int>] = [:]
        for request in requests {
            byIdentifier[request.identifier] = request
            if let parsed = Self.parsedIdentifier(request.identifier) {
                daysByUUID[parsed.id, default: []].insert(parsed.day)
            }
        }
        var complete = Set<UUID>()
        for item in items {
            let targetId = item.effectiveScheduledId
            let expectedDays = Set(Self.days(item))
            // 余分な曜日通知が残っていないことも確認する
            guard daysByUUID[targetId] == expectedDays else { continue }
            let allMatch = expectedDays.allSatisfy { day in
                guard let req = byIdentifier[Self.identifier(targetId, day: day)],
                      let trigger = req.trigger as? UNCalendarNotificationTrigger else { return false }
                let parts = trigger.dateComponents
                guard parts.hour == item.hour, parts.minute == item.minute else { return false }
                if day == 0 { return !trigger.repeats }
                return trigger.repeats && parts.weekday == day
            }
            if allMatch { complete.insert(targetId) }
        }
        return complete
    }
}
