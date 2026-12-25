import Foundation
import SwiftUI
import WebKit

/// Bilibiliのログイン状態。ログインは、公式のログインページ（WKWebView）で利用者が行う。パスワードは扱わない（このアプリは入力を見ない）。
/// ログイン後に得たCookieのうち、APIの利用に必要なものだけをKeychainへ保存する。
@MainActor
final class BilibiliAccount: ObservableObject {
    struct Profile: Equatable {
        var loggedIn = false
        var name = ""
    }

    @Published private(set) var profile = Profile()
    @Published private(set) var message = ""
    @Published private(set) var checking = false

    /// 設定に出す、今のアカウント。
    var accountText: String { profile.loggedIn ? (profile.name.isEmpty ? "ログイン中" : profile.name) : "未ログイン" }

    let cookies: BilibiliCookieVault
    private let core: BiliCore
    private var authGeneration = 0

    init(cookies: BilibiliCookieVault, core: BiliCore) {
        self.cookies = cookies
        self.core = core
        profile.loggedIn = cookies.isLoggedIn
    }

    /// ログイン状態をBilibiliに確認する（Cookieが期限切れなら、ログアウト扱いにして知らせる）。
    func refresh() async {
        guard cookies.isLoggedIn else { profile = Profile(); return }
        let gen = authGeneration
        checking = true
        defer { checking = false }
        do {
            let text = try await core.call("BiliProfile")
            guard gen == authGeneration else { return }
            let object = (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
            if let error = object["error"] as? String { message = error; return }
            if object["loggedIn"] as? Bool == true {
                profile = Profile(loggedIn: true, name: (object["name"] as? String) ?? "")
                message = ""
            } else {
                cookies.clear()
                profile = Profile()
                message = "ログインの有効期限が切れました。もう一度ログインしてください。"
            }
        } catch {
            guard gen == authGeneration else { return }
            message = "ログイン状態を確認できません：\(ErrorText.safe(error))"
        }
    }

    /// WKWebViewのCookieから、必要なものを保存する（ログインページの操作が終わったときに呼ぶ）。
    func capture(from store: WKHTTPCookieStore) async -> Bool {
        let all = await store.allCookies()
        var picked: [String: String] = [:]
        for cookie in all where (cookie.domain == "bilibili.com" || cookie.domain.hasSuffix(".bilibili.com")) && BilibiliCookieVault.allowed.contains(cookie.name) { picked[cookie.name] = cookie.value }
        guard picked["SESSDATA"] != nil else { return false }
        do {
            try cookies.store(picked)
            authGeneration += 1
            profile.loggedIn = true
            message = ""
            return true
        } catch {
            message = ErrorText.safe(error)
            return false
        }
    }

    /// ログアウト：Keychainのログイン情報と、WKWebViewに残ったBilibiliのサイトデータの両方を消す。
    func signOut() async {
        authGeneration += 1
        cookies.clear()
        profile = Profile()
        let store = WKWebsiteDataStore.default()
        let records = await store.dataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes())
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: records.filter { $0.displayName.contains("bilibili") || $0.displayName.contains("hdslb") })
    }
}

extension WKHTTPCookieStore {
    func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in getAllCookies { continuation.resume(returning: $0) } }
    }
}

/// 公式のログインページ。WebViewの設定は既定のまま（User-Agentなどを偽装しない）。
struct BilibiliLoginView: UIViewRepresentable {
    let account: BilibiliAccount
    let onFinished: () -> Void

    /// ログインのCookieは、WebKitの保存領域に残さない（取り出してKeychainへ移した後は、この画面と一緒に捨てる）。
    private static func configuration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return configuration
    }

    func makeCoordinator() -> Coordinator { Coordinator(account: account, onFinished: onFinished) }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: Self.configuration())
        view.navigationDelegate = context.coordinator
        if let url = URL(string: "https://passport.bilibili.com/login") { view.load(URLRequest(url: url)) }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let account: BilibiliAccount
        let onFinished: () -> Void
        private var done = false

        init(account: BilibiliAccount, onFinished: @escaping () -> Void) {
            self.account = account
            self.onFinished = onFinished
        }

        private static let allowedHosts = ["bilibili.com", "hdslb.com", "geetest.com", "biligame.com"]

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "about", url.absoluteString == "about:blank" {
                decisionHandler(.allow)
                return
            }
            guard scheme == "https", let host = url.host?.lowercased(),
                  Self.allowedHosts.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !done else { return }
            let store = webView.configuration.websiteDataStore.httpCookieStore
            Task { @MainActor in
                if await account.capture(from: store) {
                    guard !done else { return }
                    done = true
                    await account.refresh()
                    onFinished()
                }
            }
        }
    }
}

/// ログインの画面。
struct BilibiliLoginSheet: View {
    let account: BilibiliAccount
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            BilibiliLoginView(account: account) {
                dismiss()
                Toast.show("ログインしました。")
            }
            .navigationTitle("bilibiliにログイン")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("キャンセル") { dismiss() } } }
        }
    }
}

/// 設定の「bilibili」。
struct BilibiliPage: View {
    @ObservedObject var account: BilibiliAccount
    let openLogin: @MainActor () -> Void
    @Environment(\.openURL) private var openURL

    var body: some View {
        SettingsPage("bilibili") {
            if !account.message.isEmpty { Note(account.message, warning: true) }
            if account.profile.loggedIn {
                RowGroup {
                    ValueRow("アカウント", value: account.accountText)
                    ConfirmButton(label: "ログアウト", fills: true, title: "ログアウト", message: "高い画質の動画を保存できなくなります。", button: "ログアウト") {
                        Task { await account.signOut() }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Note("ログインすると、480pより高い画質で保存できます。")
                    Button("bilibiliにログイン", action: openLogin).buttonStyle(SmallButtonStyle(kind: .main, fills: true))
                }
                RowGroup("ログイン画面で貼り付けられないとき") {
                    Note("iPhoneの設定で、「他のAppからペースト」を「許可」にします。")
                    Button("iPhoneの設定を開く") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                        .buttonStyle(SmallButtonStyle(fills: true))
                }
            }
        }
        .task { await account.refresh() }
    }
}
