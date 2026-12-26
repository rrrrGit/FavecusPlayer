import Combine
import SwiftUI

// 設定の「再生の記録」と「自動リスト」。

/// 自動リストの設定（曲数・条件）。この端末だけ。同期しない。
struct AutoListPage: View {
    @ObservedObject var store: AutoListSettingsStore
    let player: PlaybackEngine?

    private func change(_ edit: (inout AutoListSettings) -> Void) {
        var next = store.settings
        edit(&next)
        store.set(next)
    }

    var body: some View {
        let settings = store.settings
        SettingsPage("自動リスト") {
            RowGroup("ホームに出す曲の数（このiPhoneだけ）") {
                ForEach(AutoListSettings.kinds, id: \.self) { kind in
                    PickRow(title: AutoListSettings.listName(kind), options: AutoListSettings.limitChoices.map { ($0, "\($0)曲まで") }, value: settings.limits[kind] ?? 50) { count in
                        change { $0.limits[kind] = count }
                    }
                    .rowCard()
                }
            }
            RowGroup("条件") {
                PickRow(title: "「よく聴く曲」に入る回数", options: AutoListSettings.frequentMinChoices.map { ($0, "\($0)回以上") }, value: settings.frequentMin) { count in
                    change { $0.frequentMin = count }
                }
                .rowCard()
                PickRow(title: "「最近追加した曲」の期間", options: AutoListSettings.recentDaysChoices.map { ($0, $0 == 0 ? "すべて" : "\($0)日以内") }, value: settings.recentDays) { days in
                    change { $0.recentDays = days }
                }
                .rowCard()
            }
            RowGroup {
                ValueRow("再生履歴") {
                    ConfirmButton(label: "履歴を消す", title: "履歴を消す", message: "「最近聴いた曲」が空になります。再生回数は変わりません。元に戻せません。", button: "履歴を消す") {
                        guard let history = player?.history else { return }
                        Task { Toast.show(await history.clear() ? "再生履歴を消しました。" : "再生履歴を消せませんでした。") }
                    }
                }
                ValueRow("最初の設定") {
                    Button("元に戻す") {
                        store.set(AutoListSettings())
                        Toast.show("最初の設定に戻しました。")
                    }
                    .buttonStyle(SmallButtonStyle())
                }
            }
        }
    }
}

/// 再生の記録：月ごとの回数・時間と、よく聴いた曲。回数は、同期したほかの端末の分を含む。
struct StatsPage: View {
    private enum Measure { case plays, seconds }

    let services: Services
    @State private var stats: PlayStats?
    @State private var revision = 0
    @State private var measure = Measure.plays
    @State private var thisMonth = true
    @State private var month: String?
    @State private var limit = 10

    var body: some View {
        SettingsPage("再生の記録") {
            if let stats {
                totals(stats)
                months(stats.months)
                songs(thisMonth ? stats.thisMonthTop : stats.top)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .task(id: revision) { stats = await services.player?.playStats() ?? PlayStats() }
        .onReceive(services.extrasChanges) { revision = $0 }
    }

    private func totals(_ stats: PlayStats) -> some View {
        HStack(alignment: .top, spacing: 34) {
            total("\(stats.total.formatted())回", "再生した回数")
            total(PlayTimeStore.formatDuration(stats.totalSeconds), "このiPhoneで聴いた時間")
        }
        .padding(.horizontal, 2)
    }

    private func total(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(size: 25, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.system(size: 13)).foregroundStyle(Theme.muted)
        }
        .accessibilityElement(children: .combine)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.text).padding(.horizontal, 2).accessibilityAddTraits(.isHeader)
    }

    // MARK: 月ごと

    private func months(_ months: [StatsMonth]) -> some View {
        let amount: (StatsMonth) -> Int = { measure == .plays ? $0.plays : Int($0.seconds) }
        let peak = max(1, months.map(amount).max() ?? 1)
        let selected = months.first { $0.month == month } ?? months.last
        return VStack(alignment: .leading, spacing: 10) {
            heading("月ごと")
            Chips([(Measure.plays, "回数"), (Measure.seconds, "時間")], value: measure) { measure = $0 }
            if let selected { Text(describe(selected)).font(.system(size: 14)).monospacedDigit().foregroundStyle(Theme.text).padding(.horizontal, 2) }
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(months) { item in
                    let value = amount(item), on = item.month == selected?.month
                    Button { month = item.month } label: {
                        VStack(spacing: 6) {
                            Spacer(minLength: 0)
                            Rectangle().fill(on ? Theme.accent : Color(hex: 0x7D6FC4)).frame(height: value > 0 ? max(3, 108 * CGFloat(value) / CGFloat(peak)) : 0)
                            Text(monthNumber(item)).font(.system(size: 11)).monospacedDigit().foregroundStyle(on ? Theme.text : Theme.muted)
                        }
                        .frame(maxWidth: .infinity).frame(height: 140).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(describe(item))
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }

    private func monthNumber(_ item: StatsMonth) -> String { String(Int(item.month.suffix(2)) ?? 0) }

    private func describe(_ item: StatsMonth) -> String {
        let value = measure == .plays ? "\(item.plays)回" : PlayTimeStore.formatDuration(item.seconds)
        return "\(item.month.prefix(4))年\(monthNumber(item))月　\(value)"
    }

    // MARK: よく聴いた曲

    private func songs(_ items: [StatsSong]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("よく聴いた曲")
            Chips([(true, "今月"), (false, "すべて")], value: thisMonth) { thisMonth = $0; limit = 10 }
            if items.isEmpty { Note("まだ記録がありません。") }
            VStack(spacing: 0) {
                ForEach(Array(items.prefix(limit).enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 12) {
                        Text("\(index + 1)").foregroundStyle(Theme.muted).frame(width: 18, alignment: .trailing)
                        Text(item.title).foregroundStyle(Theme.text).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(item.count)回").foregroundStyle(Theme.muted)
                    }
                    .font(.system(size: 14.5)).monospacedDigit().padding(.vertical, 9)
                }
            }
            if items.count > limit { Button("さらに表示") { limit += 20 }.buttonStyle(SmallButtonStyle(fills: true)) }
        }
    }
}
