import Foundation
import UserNotifications
#if canImport(AlarmKit)
import ActivityKit
import AlarmKit
import AppIntents
import SwiftUI
#endif

enum AlarmAuthorization: Equatable { case authorized, denied, unsupported }

struct AlarmSnapshot: Equatable {
    var id: UUID
    var state: String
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
    func requestAuthorization() async -> AlarmAuthorization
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
    func completeIDs(for items: [AlarmItem]) async -> Set<UUID>? { await scheduledIDs() }
    func scheduledSnapshots() async -> [AlarmSnapshot]? { nil }
}

/// iOS 26未満、またはAlarmKitのない環境。
struct UnsupportedAlarmScheduler: AlarmScheduling {
    func requestAuthorization() async -> AlarmAuthorization { .unsupported }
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
        // 同じIDの予約があれば、置き換える
        try? AlarmManager.shared.cancel(id: item.id)
        _ = try await AlarmManager.shared.schedule(id: item.id, configuration: configuration)
    }

    func cancel(id: UUID) async {
        try? AlarmManager.shared.cancel(id: id)
    }

    func scheduledIDs() async -> Set<UUID>? {
        guard let alarms = try? AlarmManager.shared.alarms else { return nil }
        return Set(alarms.map { $0.id })
    }

    func scheduledSnapshots() async -> [AlarmSnapshot]? {
        guard let alarms = try? AlarmManager.shared.alarms else { return nil }
        return alarms.map { AlarmSnapshot(id: $0.id, state: String(describing: $0.state)) }
    }

    static func weekdays(_ numbers: Set<Int>) -> [Locale.Weekday] {
        let all: [Int: Locale.Weekday] = [1: .sunday, 2: .monday, 3: .tuesday, 4: .wednesday, 5: .thursday, 6: .friday, 7: .saturday]
        return numbers.sorted().compactMap { all[$0] }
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

    func requestAuthorization() async -> AlarmAuthorization {
        do { return try await center.requestAuthorization(options: [.alert, .sound]) ? .authorized : .denied }
        catch { return .denied }
    }

    func schedule(_ item: AlarmItem, soundName: String?, songTitle: String?) async throws {
        guard item.isValid else { throw AlarmError.invalid }
        guard await requestAuthorization() == .authorized else {
            throw AlarmError.sound("設定でFavecusPlayerの通知を許可してください。")
        }
        let content = UNMutableNotificationContent()
        content.title = AlarmAlertTitle.make(label: item.label, songTitle: songTitle)
        content.sound = soundName.map { UNNotificationSound(named: UNNotificationSoundName(rawValue: $0)) } ?? .default
        content.interruptionLevel = .active
        await cancel(id: item.id)
        do {
            for day in Self.days(item) {
                var parts = DateComponents(hour: item.hour, minute: item.minute, second: 0)
                if day != 0 { parts.weekday = day }
                let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: day != 0)
                let request = UNNotificationRequest(identifier: Self.identifier(item.id, day: day), content: content, trigger: trigger)
                try await center.add(request)
            }
            guard await completeIDs(for: [item])?.contains(item.id) == true else {
                throw AlarmError.sound("すべての通知を予約できませんでした。通知の件数を確認してください。")
            }
        } catch {
            await cancel(id: item.id)
            throw error
        }
    }

    func cancel(id: UUID) async {
        center.removePendingNotificationRequests(withIdentifiers: (0...7).map { Self.identifier(id, day: $0) })
    }

    func scheduledIDs() async -> Set<UUID>? {
        let requests = await center.pendingNotificationRequests()
        return Set(requests.compactMap { request -> UUID? in
            let parts = request.identifier.split(separator: ".")
            guard parts.count == 4, parts[0] == "favecus", parts[1] == "alarm" else { return nil }
            return UUID(uuidString: String(parts[2]))
        })
    }

    func completeIDs(for items: [AlarmItem]) async -> Set<UUID>? {
        let requests = await center.pendingNotificationRequests()
        let ids = Set(requests.map(\.identifier))
        return Set(items.filter { item in
            Self.days(item).allSatisfy { ids.contains(Self.identifier(item.id, day: $0)) }
        }.map(\.id))
    }
}
