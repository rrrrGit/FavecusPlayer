import SwiftUI

// 設定の「同期」と「接続の設定」。言葉は、PC版の設定と同じ。

/// 同期の操作の実行と、その結果。2つのページで同じものを使い、操作が重ならないようにする。
@MainActor
final class SyncWork: ObservableObject {
    static let shared = SyncWork()

    @Published private(set) var busy = false
    @Published private(set) var message: String?

    /// done は、成功したときに短く知らせる文。失敗の理由は、ページに残す。
    func run(done: String? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            do {
                try await action()
                if let done { Toast.show(done) }
            } catch {
                message = ErrorText.safe(error)
            }
            busy = false
        }
    }

    func clear() { if !busy { message = nil } }
}

private struct SyncFormError: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

/// 失敗の理由と、コピーのボタン。
private struct SyncProblem: View {
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Note(message, warning: true)
            Button("エラーの内容をコピー") {
                Clipboard.copy(message)
                Toast.show("コピーしました。")
            }
            .buttonStyle(SmallButtonStyle())
        }
    }
}

struct SyncPage: View {
    @ObservedObject var sync: SyncCoordinator
    let openSetup: @MainActor () -> Void
    @StateObject private var work = SyncWork.shared
    @State private var turningOn = false

    private var status: SyncStatus { sync.status }
    private var ready: Bool { status.configured && status.signedIn }

    var body: some View {
        SettingsPage("同期") {
            RowGroup {
                SwitchRow("ほかの端末と同期する", help: "プレイリスト、お気に入り、再生回数、サムネイルをそろえます。保存した音声と動画は、端末ごとに残ります。止めてもデータは消えません。", isOn: Binding(get: { status.enabled || turningOn }, set: { turn($0) }))
                    .rowCard()
                    .disabled(work.busy)
                if status.enabled, status.state != .blocked {
                    ValueRow("状態", detail: stateText, warning: status.state == .error) {
                        Button("今すぐ同期") {
                            work.run { if await sync.syncNow() { Toast.show("同期しました。") } }
                        }
                        .buttonStyle(SmallButtonStyle())
                        .disabled(work.busy || status.state == .syncing)
                    }
                }
            }
            if status.state == .blocked { blocked }
            if !status.extrasNotice.isEmpty { Note(status.extrasNotice, warning: true) }
            if let message = work.message { SyncProblem(message: message) }
            NavigationLink(value: SettingsRoute.syncSetup) { LinkRow("接続の設定", value: ready ? "設定済み" : "未設定") }.buttonStyle(.plain)
        }
        .onAppear { work.clear() }
    }

    /// サーバーの内容を確かめられず、止まっているとき。
    private var blocked: some View {
        VStack(alignment: .leading, spacing: 8) {
            Note("停止しています。\(status.message)", warning: true)
            if status.canUnblock {
                ConfirmButton(label: "サーバーの内容に合わせる", kind: .main, fills: true, title: "サーバーの内容に合わせる", message: "この端末のプレイリストを、サーバーの内容に置き換えます。置き換える前の内容は、バックアップに残します。", button: "合わせる") {
                    work.run(done: "サーバーの内容に合わせました。") { try await sync.unblock(mode: "restore") }
                }
                ConfirmButton(label: "この端末の内容に合わせる", fills: true, title: "この端末の内容に合わせる", message: "サーバーとほかの端末にだけある内容は削除されます。", button: "合わせる") {
                    work.run(done: "同期しました。") { try await sync.unblock(mode: "keep") }
                }
            }
        }
        .disabled(work.busy)
    }

    private func turn(_ on: Bool) {
        if !on { sync.disable(); return }
        turningOn = true
        guard ready else {
            openSetup()
            Task { turningOn = false } // スイッチの見た目を、オフへ戻す
            return
        }
        work.run {
            defer { turningOn = false }
            try await sync.enable()
        }
    }

    private var stateText: String {
        var waiting = ""
        if status.pending > 0 { waiting += "未送信 \(status.pending)件。" }
        if status.conflicts > 0 { waiting += "保留 \(status.conflicts)件。" }
        switch status.state {
        case .syncing: return "同期しています…"
        case .error: return "同期できませんでした。つながると自動でやり直します。\(status.message) \(waiting)"
        case .idle, .off, .blocked:
            guard status.lastSyncAt > 0 else { return "まだ同期していません。\(waiting)" }
            let when = Date(timeIntervalSince1970: status.lastSyncAt / 1000).formatted(.dateTime.month().day().hour().minute())
            return "最後の同期 \(when) \(waiting)"
        }
    }
}

/// 接続先とサインイン。「コードを送る」「サインイン」の前に、入力した接続先が未保存なら、自動で保存する。
struct SyncSetupPage: View {
    @ObservedObject var sync: SyncCoordinator
    @StateObject private var work = SyncWork.shared
    @State private var url: String
    @State private var key = ""
    @State private var email: String
    @State private var code = ""
    /// コードを送った時刻。メールを見に行って戻っても、1時間は入力欄を残す。
    @AppStorage("syncCodeSentAt") private var codeSentAt = 0.0

    init(sync: SyncCoordinator) {
        self.sync = sync
        _url = State(initialValue: sync.status.url)
        _email = State(initialValue: sync.status.email)
    }

    private var status: SyncStatus { sync.status }
    private var waitsForCode: Bool { Date().timeIntervalSince1970 - codeSentAt < 3600 }

    var body: some View {
        SettingsPage("接続の設定") {
            if let message = work.message { SyncProblem(message: message) }
            RowGroup("接続先（Supabase）") {
                field("Project URL") { TextField("", text: $url, prompt: Text(verbatim: "https://xxxx.supabase.co")).keyboardType(.URL) }
                field("公開キー（anon / publishable）") { SecureField(status.configured ? "保存済み" : "", text: $key) }
                Note("service_roleキーとsecretキーは入力しないでください。", warning: true)
                Button("接続先を保存") { work.run { try await saveConnection() } }
                    .buttonStyle(SmallButtonStyle(fills: true))
                    .disabled(work.busy || status.enabled)
                if status.enabled { Note("同期をオフにすると、接続先を変えられます。") }
            }
            RowGroup("サインイン") {
                if status.signedIn { ValueRow("サインイン中", value: status.email) }
                field("メールアドレス") { TextField("", text: $email).keyboardType(.emailAddress).textContentType(.emailAddress) }
                Button("コードを送る") {
                    work.run(done: "メールで届いたコードを入力してください。") {
                        try await ensureConnection()
                        try await sync.sendCode(email: email)
                        code = ""
                        codeSentAt = Date().timeIntervalSince1970
                    }
                }
                .buttonStyle(SmallButtonStyle(fills: true))
                .disabled(work.busy || email.isEmpty)
                if waitsForCode {
                    field("届いたコード") { TextField("", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode) }
                    Button("サインイン") {
                        work.run(done: "サインインしました。") {
                            try await ensureConnection()
                            try await sync.verifyCode(email: email, code: code)
                            code = ""
                            codeSentAt = 0
                        }
                    }
                    .buttonStyle(SmallButtonStyle(kind: .main, fills: true))
                    .disabled(work.busy || code.isEmpty)
                }
            }
            RowGroup {
                if status.signedIn {
                    ConfirmButton(label: "サインアウト", fills: true, title: "サインアウト", message: "このiPhoneのサインイン情報を消します。同期したデータは消えません。", button: "サインアウト") {
                        sync.signOut()
                        Toast.show("サインアウトしました。")
                    }
                }
                ConfirmButton(label: "接続を初期化", fills: true, title: "接続を初期化", message: "別の接続先やアカウントへ切り替えるために、同期の紐付けを消します。この端末のプレイリストは変わりません。", button: "初期化する") {
                    sync.resetLink()
                    Toast.show("初期化しました。")
                }
            }
            .disabled(work.busy || status.enabled)
        }
        .onAppear { work.clear() }
    }

    private func field<Field: View>(_ title: String, @ViewBuilder _ content: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 13)).foregroundStyle(Theme.muted).padding(.horizontal, 2).accessibilityHidden(true)
            content().textInputAutocapitalization(.never).autocorrectionDisabled().fieldStyle().accessibilityLabel(title)
        }
        .padding(.bottom, 4)
    }

    /// 入力した接続先を保存する。キーが空欄のときは、保存済みのキーを使う（URLを変えるときは、キーも必要）。
    private func saveConnection() async throws {
        let nextURL = url.trimmingCharacters(in: .whitespacesAndNewlines), nextKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nextURL.isEmpty else { throw SyncFormError("Project URLを入力してください。") }
        if nextKey.isEmpty {
            guard status.configured else { throw SyncFormError("公開キーを入力してください。") }
            guard nextURL == status.url else { throw SyncFormError("接続先を変えるときは、公開キーも入力してください。") }
        } else {
            try await sync.configure(url: nextURL, anonKey: nextKey)
            url = sync.status.url
            key = ""
        }
        Toast.show("接続先を保存しました。")
    }

    private func ensureConnection() async throws {
        guard !status.configured || !key.isEmpty || url.trimmingCharacters(in: .whitespacesAndNewlines) != status.url else { return }
        try await saveConnection()
    }
}
