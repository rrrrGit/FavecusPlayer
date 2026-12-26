import Foundation

/// 画面に出すアプリの情報。
enum AppInfo {
    static let name = "FavecusPlayer"
    static let stage = "v0.8.3"

    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?" }
    static var versionText: String { "\(name) \(version)" }
}
