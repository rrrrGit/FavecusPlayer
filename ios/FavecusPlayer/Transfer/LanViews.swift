import SwiftUI

// 同じWi-FiのPCから受け取る画面（設定の「書き出しと取り込み」の先頭と、受け取りのシート）。

/// 設定の「PCから受け取る（同じWi-Fi）」。つなぐ前は手順を、つないだあとはボタンを出す。
struct LanGroup: View {
    @ObservedObject var receiver: LanReceiver
    let open: @MainActor () -> Void
    static let checkLabel = "このiPhoneにないものを調べる"

    var body: some View {
        RowGroup("PCから受け取る（同じWi-Fi）") {
            if let name = receiver.paired {
                ValueRow(name, detail: "つないだことのあるPC") {
                    ConfirmButton(label: "解除", title: "\(name)との接続を解除", message: "もう一度受け取るには、PCの画面のQRコードを読み取ります。受け取った動画と音声は残ります。", button: "解除する") { receiver.forget() }
                        .disabled(receiver.isReceiving)
                }
                Button(receiver.isReceiving ? "受け取りの状況を見る" : Self.checkLabel) {
                    if !receiver.isReceiving { receiver.check() }
                    open()
                }
                .buttonStyle(SmallButtonStyle(kind: .main, fills: true))
            } else {
                Note("1. PCのFavecusPlayerで「設定」の「書き出しと取り込み」を開き、「iPhoneから受け取れるようにする」をオンにします。\n2. 出てきたQRコードを、iPhoneの「カメラ」で読み取ります。")
            }
        }
        .onAppear { receiver.reload() }
    }
}

/// PCとつなぐ・受け取るものを選ぶ・受け取る。
struct LanSheet: View {
    @ObservedObject var receiver: LanReceiver
    @ObservedObject var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    /// 受け取らない種類。
    @State private var excluded: Set<LanReceiver.Kind> = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 40)
            }
            .background(Theme.background)
            .navigationTitle("PCから受け取る")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("閉じる") { dismiss() } }
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .onAppear { receiver.isPresented = true }
        .onDisappear { receiver.dismissed() }
    }

    @ViewBuilder
    private var content: some View {
        switch receiver.phase {
        case .idle: Button(LanGroup.checkLabel) { receiver.check() }.buttonStyle(SmallButtonStyle(kind: .main, fills: true)).disabled(receiver.paired == nil)
        case .confirming(let link):
            ValueRow(link.name, detail: "つなぐPC")
            Note("自分のPCの画面に出ているQRコードを読み取ったときだけ、続けてください。")
            Button("つなぐ") { receiver.confirm() }.buttonStyle(SmallButtonStyle(kind: .main, fills: true))
        case .checking:
            VStack(spacing: 14) {
                ProgressView()
                Text("PCを調べています…").font(.system(size: 14)).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity).padding(.top, 40)
            Note("「ローカルネットワーク上のデバイス」を探す許可を求められたら、「許可」を選んでください。")
        case .choosing(let plan): chooser(plan)
        case .receiving(let progress): receiving(progress)
        case .done(let outcome):
            Note(outcome.text)
            if outcome.left > 0 { Button("残りを受け取る") { receiver.check() }.buttonStyle(SmallButtonStyle(kind: .main, fills: true)) }
        case .failed(let message):
            Note(message, warning: true)
            if receiver.paired != nil { Button("もう一度試す") { receiver.check() }.buttonStyle(SmallButtonStyle(kind: .main, fills: true)) }
        }
    }

    // MARK: 選ぶ

    /// 受け取る範囲：すべてか、いちばん上のリスト1つ（中のリストも含む）。
    private var scopes: [(String, String)] {
        guard let document = store.document else { return [("*", "すべて")] }
        let lists = Dictionary(document.playlists.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return [("*", "すべて")] + document.rootPlaylistIds.compactMap { id in lists[id].map { (id, $0) } }
    }

    @ViewBuilder
    private func chooser(_ plan: LanReceiver.Plan) -> some View {
        let kinds = Set(LanReceiver.Kind.allCases).subtracting(excluded), chosen = plan.chosen(kinds)
        PickRow(title: "リスト", options: scopes, value: receiver.scope) { receiver.choose(scope: $0) }.rowCard()
        if plan.items.isEmpty, !receiver.isPlanning {
            Note("PCから新しく受け取るものはありません。")
        } else {
            RowGroup("受け取るもの") {
                ForEach(LanReceiver.Kind.allCases, id: \.self) { kind in
                    // 動画も受け取る曲の音声は、数に入れない（重ねて受け取らないため）
                    let items = plan.chosen(kinds.union([kind])).filter { $0.kind == kind }
                    if !items.isEmpty {
                        SwitchRow("\(Self.name(kind)) \(items.count)件（\(byteText(items.reduce(0) { $0 + $1.bytes }))）", isOn: Binding(
                            get: { !excluded.contains(kind) },
                            set: { if $0 { excluded.remove(kind) } else { excluded.insert(kind) } }
                        ))
                        .rowCard()
                    }
                }
            }
            Button(chosen.isEmpty ? "受け取る" : "\(chosen.count)件を受け取る（\(byteText(chosen.reduce(0) { $0 + $1.bytes }))）") { receiver.receive(kinds) }
                .buttonStyle(SmallButtonStyle(kind: .main, fills: true))
                .disabled(chosen.isEmpty || receiver.isPlanning)
        }
    }

    private static func name(_ kind: LanReceiver.Kind) -> String {
        switch kind {
        case .local: return "PCに追加したファイル"
        case .video: return "保存済みの動画"
        case .audio: return "保存済みの音声"
        case .cover: return "PCで設定したサムネイル"
        }
    }

    // MARK: 受け取る

    @ViewBuilder
    private func receiving(_ progress: LanReceiver.Progress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ProgressView(value: Double(progress.bytes), total: Double(max(progress.totalBytes, 1))).tint(Theme.accent)
            HStack {
                Text("\(progress.done) / \(progress.total)件")
                Spacer()
                Text("\(byteText(progress.bytes)) / \(byteText(progress.totalBytes))")
            }
            .font(.system(size: 13)).monospacedDigit().foregroundStyle(Theme.muted)
        }
        .padding(.top, 10)
        Note("この画面は閉じてもかまいませんが、FavecusPlayerは開いたままにしてください。途中で切れても、届いた分は残り、次は続きから受け取れます。")
        Button("中止") { receiver.stop() }.buttonStyle(SmallButtonStyle(fills: true))
    }
}
