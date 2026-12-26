import SwiftUI
import UIKit

// 設定の「書き出しと取り込み」と、取り込むリストを選ぶシート。

struct TransferPage: View {
    let receiver: LanReceiver?
    let exporter: ExportCoordinator?
    let openReceiver: @MainActor () -> Void
    let openPicker: (@MainActor () -> Void)?

    var body: some View {
        SettingsPage("書き出しと取り込み") {
            if let receiver { LanGroup(receiver: receiver, open: openReceiver) }
            if let exporter { ExportGroup(coordinator: exporter) }
            if let openPicker {
                RowGroup("取り込む") {
                    Button("ファイルを選ぶ", action: openPicker).buttonStyle(SmallButtonStyle(fills: true))
                }
            }
        }
    }
}

/// すべてのリストをZIPに書き出し、共有の画面へ渡す。
private struct ExportGroup: View {
    @ObservedObject var coordinator: ExportCoordinator
    @State private var includesMedia = false
    @State private var result: String?
    /// 何回目の書き出しか。前の共有の後片付けが、新しい書き出しを消さないようにする。
    @State private var round = 0

    private var working: Bool { coordinator.phase == .working }

    var body: some View {
        RowGroup("書き出す") {
            SwitchRow("音楽ファイルも含める", help: "このiPhoneに入れたファイルも、いっしょに書き出します。オフでは、曲名やURLなどの情報だけです。", isOn: $includesMedia)
                .rowCard()
                .disabled(working)
            Button(action: run) {
                if working { Text("書き出しています…") } else { Label("すべてのリストを書き出す", systemImage: "square.and.arrow.up") }
            }
            .buttonStyle(SmallButtonStyle(fills: true))
            .disabled(working)
            if case .failed(let message) = coordinator.phase { Note("書き出せませんでした。\(message)", warning: true) }
            if let result { Note(result) }
        }
    }

    private func run() {
        result = nil
        round += 1
        let mine = round
        Task {
            await coordinator.run(mode: includesMedia ? "media" : "information")
            guard case .ready(let made) = coordinator.phase else { return }
            if made.missing > 0 { result = "見つからないファイルが\(made.missing)件ありました。その曲は、情報だけが入っています。" }
            else if made.omitted > 0 { result = "このiPhoneのファイル\(made.omitted)件は、曲の情報だけが入っています。" }
            let controller = UIActivityViewController(activityItems: [made.url], applicationActivities: nil)
            controller.completionWithItemsHandler = { _, _, _, _ in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000) // 渡した先が読み終わるのを待つ
                    if round == mine, coordinator.phase == .ready(made) { coordinator.cleanup() }
                }
            }
            Popup.present(controller)
        }
    }
}

/// ZIPから取り込むリストを選ぶ。
struct ImportSheet: View {
    @ObservedObject var coordinator: ImportCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) { content }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 40)
            }
            .background(Theme.background)
            .navigationTitle("取り込む")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(plan == nil ? "閉じる" : "キャンセル") { dismiss() }.disabled(coordinator.isBusy) // 取り込み中は閉じられない
                }
                if let plan {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("取り込む") { run(plan) }.disabled(picked.isEmpty)
                    }
                }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(coordinator.isBusy)
        .onDisappear { if !coordinator.isBusy { coordinator.cancel() } } // 一時コピーとアクセス権を後始末する
    }

    private var plan: ImportPlan? {
        if case .choosing(let plan) = coordinator.phase { return plan }
        return nil
    }

    @ViewBuilder
    private var content: some View {
        switch coordinator.phase {
        case .idle: ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
        case .preparing: waiting("ファイルを調べています…")
        case .importing: waiting("取り込んでいます。このままお待ちください。")
        case .choosing(let plan): chooser(plan)
        case .done(let outcome): Note(Self.text(outcome))
        case .failed(let message):
            Note("取り込めませんでした。リストは変わっていません。\(message)", warning: true)
            Button("エラーの内容をコピー") { Clipboard.copy(message) }.buttonStyle(SmallButtonStyle())
        }
    }

    private func waiting(_ text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView()
            Text(text).font(.system(size: 14)).foregroundStyle(Theme.muted)
        }
        .frame(maxWidth: .infinity).padding(.top, 40)
    }

    // MARK: リストを選ぶ

    private struct Row: Identifiable {
        let list: ImportList
        let depth: Int
        var id: String { list.id }
    }

    /// 上のリストの下に、中のリストを並べる。
    private func rows(_ plan: ImportPlan) -> [Row] {
        let byId = Dictionary(plan.lists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>(), rows: [Row] = []
        func add(_ id: String, _ depth: Int) {
            guard let list = byId[id], seen.insert(id).inserted else { return }
            rows.append(Row(list: list, depth: depth))
            for child in list.childIds { add(child, depth + 1) }
        }
        for id in plan.rootPlaylistIds { add(id, 0) }
        for list in plan.lists { add(list.id, 0) }
        return rows
    }

    /// 選んだリストの中にあり、いっしょに取り込まれるリスト（もう同じものがあるリストは、それか上の「もうあります」のリストを直接選んだときだけ）。規則は共通JSの Tree.Selection と同じ。
    private func included(_ plan: ImportPlan) -> Set<String> {
        let byId = Dictionary(plan.lists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var found = Set<String>()
        func collect(_ start: Set<String>, skipping known: Set<String>) {
            var seen = Set<String>(), next = start.flatMap { byId[$0]?.childIds ?? [] }
            while let id = next.popLast() {
                if !known.contains(id), seen.insert(id).inserted { next += byId[id]?.childIds ?? [] }
            }
            found.formUnion(seen)
        }
        collect(picked.subtracting(plan.identicalIds), skipping: plan.identicalIds)
        collect(picked.intersection(plan.identicalIds), skipping: [])
        return found
    }

    @ViewBuilder
    private func chooser(_ plan: ImportPlan) -> some View {
        let included = self.included(plan)
        if plan.mode == "information" { Note("曲の情報だけのファイルです。動画と音声は入っていません。") }
        LazyVStack(spacing: 7) {
            ForEach(rows(plan)) { row in
                let covered = included.contains(row.id), on = covered || picked.contains(row.id)
                Button {
                    if picked.contains(row.id) { picked.remove(row.id) } else { picked.insert(row.id) }
                } label: {
                    HStack(spacing: 12) {
                        CheckMark(on: on)
                        Text(row.list.name).font(.system(size: 15)).foregroundStyle(Theme.text).lineLimit(2).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(plan.identicalIds.contains(row.id) ? "もうあります" : "\(row.list.count)曲").font(.system(size: 13)).monospacedDigit().foregroundStyle(Theme.muted)
                    }
                    .rowCard()
                    .opacity(covered ? 0.55 : 1)
                }
                .buttonStyle(.plain)
                .disabled(covered)
                .accessibilityAddTraits(on ? .isSelected : [])
                .padding(.leading, CGFloat(min(row.depth, 4)) * 20)
            }
        }
        // 初めは、同じ内容のリストがもうあるものを外しておく
        .onAppear { if picked.isEmpty { picked = Set(plan.rootPlaylistIds).subtracting(plan.identicalIds) } }
        if !plan.downloads.isEmpty || plan.fillable > 0 {
            RowGroup {
                if !plan.downloads.isEmpty { Note("保存済みの動画と音声\(plan.downloads.count)件も、曲といっしょに取り込みます。") }
                if plan.fillable > 0 { Note("ファイルがない曲のうち、\(plan.fillable)曲にファイルを入れます。") }
                Button("動画と音声だけを取り込む") { run(nil) }.buttonStyle(SmallButtonStyle(fills: true))
            }
        }
    }

    /// plan が nil のときは、リストを増やさず、この端末にある曲の動画・音声だけを取り込む。
    private func run(_ plan: ImportPlan?) {
        let ids = plan.map { plan -> [String] in
            let included = self.included(plan)
            return plan.lists.map(\.id).filter { picked.contains($0) && !included.contains($0) }
        }
        Task {
            if let ids { await coordinator.commit(ids: ids) } else { await coordinator.importMediaOnly() }
            // 伝えることが残らないときは、閉じて短く知らせる
            guard case .done(let outcome) = coordinator.phase, outcome.downloadsFailed + outcome.missing + outcome.omitted + outcome.skippedIdentical == 0 else { return }
            dismiss()
            Toast.show(Self.text(outcome))
        }
    }

    private static func text(_ outcome: ImportOutcome) -> String {
        var parts: [String] = []
        if outcome.imported > 0 { parts.append("\(outcome.imported)個のリストを取り込みました。") }
        if outcome.downloaded > 0 { parts.append("動画と音声\(outcome.downloaded)件を取り込みました。") }
        if outcome.filled > 0 { parts.append("ファイルがなかった\(outcome.filled)曲を、再生できるようにしました。") }
        if parts.isEmpty { parts.append("新しく取り込むものはありませんでした。") }
        if outcome.skippedIdentical > 0 { parts.append("\(outcome.skippedIdentical)個のリストは、もうあるため取り込みませんでした。") }
        if outcome.downloadsFailed > 0 { parts.append("動画と音声\(outcome.downloadsFailed)件は、読み取れませんでした。") }
        if outcome.missing > 0 { parts.append("見つからないファイルが\(outcome.missing)件ありました。その曲は、情報だけを取り込みました。") }
        if outcome.omitted > 0 { parts.append("PCのファイル\(outcome.omitted)件は、曲の情報だけを取り込みました。") }
        return parts.joined(separator: "\n")
    }
}
