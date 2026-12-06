import Foundation
import UIKit

/// 保存済みの動画・音声ファイルを「曲名.mp4」等の分かりやすい名前で一時複製し、共有シート（「ファイルに保存」等）へ渡す。
/// 元の保存済みファイル（Application Support 内）は一切移動・変更しない。
enum MediaShareFile {
    struct Prepared: Equatable {
        let fileURL: URL
        let cleanupDirectory: URL
    }

    static let tempFolderName = "favecus-media-share"
    /// UTF-8 で 3 バイト文字（日本語）が並んでもファイル名上限（255 バイト）を超えない文字数上限。
    static let maxBaseLength = 75
    private static let forbiddenChars = CharacterSet(charactersIn: "/\\:*?\"<>|")
        .union(.controlCharacters)
        .union(.newlines)
    private static let trimChars = CharacterSet(charactersIn: " ._-")

    /// 曲名から iOS「ファイル」アプリ等で安全なファイル名を組み立てる。
    static func sanitizedFileName(title: String, fallbackName: String, pathExtension: String) -> String {
        let ext = pathExtension.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedTitle = sanitizeBase(title, strippingExtension: ext)
        let cleanedFallback = sanitizeBase((fallbackName as NSString).deletingPathExtension, strippingExtension: ext)
        let base = !cleanedTitle.isEmpty ? cleanedTitle : (!cleanedFallback.isEmpty ? cleanedFallback : "media")
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    private static func sanitizeBase(_ raw: String, strippingExtension ext: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ext.isEmpty, text.lowercased().hasSuffix(".\(ext)") {
            text = String(text.dropLast(ext.count + 1))
        }
        var out = ""
        out.reserveCapacity(min(text.count, maxBaseLength))
        var prevSpace = false
        for scalar in text.unicodeScalars {
            if Self.forbiddenChars.contains(scalar) {
                if out.last != "_" { out.append("_") }
                prevSpace = false
            } else if CharacterSet.whitespaces.contains(scalar) {
                if !prevSpace { out.append(" "); prevSpace = true }
            } else {
                out.unicodeScalars.append(scalar)
                prevSpace = false
            }
        }
        var trimmed = out.trimmingCharacters(in: Self.trimChars)
        if trimmed.count > maxBaseLength {
            trimmed = String(trimmed.prefix(maxBaseLength)).trimmingCharacters(in: Self.trimChars)
        }
        return trimmed
    }

    /// 共有用の一時コピー（APFS 上では Copy-on-Write で高速・省容量）を作る。
    static func prepare(source: URL, title: String, baseTempDirectory: URL = FileManager.default.temporaryDirectory) throws -> Prepared {
        let fm = FileManager.default
        guard fm.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        cleanupStale(in: baseTempDirectory)
        let root = baseTempDirectory.appendingPathComponent(tempFolderName, isDirectory: true)
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = sanitizedFileName(title: title, fallbackName: source.lastPathComponent, pathExtension: source.pathExtension)
        let dest = dir.appendingPathComponent(name)
        try fm.copyItem(at: source, to: dest)
        return Prepared(fileURL: dest, cleanupDirectory: dir)
    }

    static func cleanup(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 前回のクラッシュ等で残った古い一時共有ディレクトリを掃除する。
    static func cleanupStale(in baseTempDirectory: URL = FileManager.default.temporaryDirectory, olderThan seconds: TimeInterval = 3600, now: Date = Date()) {
        let fm = FileManager.default
        let root = baseTempDirectory.appendingPathComponent(tempFolderName, isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else { return }
        for item in items {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(modified) >= seconds {
                try? fm.removeItem(at: item)
            }
        }
    }
}

/// 最前面の ViewController から iOS 標準共有シート（「ファイルに保存」「ビデオを保存」「AirDrop」等）を表示する。
@MainActor
enum MediaSharePresenter {
    static func present(source: URL, title: String) {
        guard let prepared = try? MediaShareFile.prepare(source: source, title: title),
              let host = topViewController() else { return }
        let activity = UIActivityViewController(activityItems: [prepared.fileURL], applicationActivities: nil)
        activity.completionWithItemsHandler = { _, _, _, _ in
            // 一部の共有拡張が閉じた直後まで参照する場合があるため、少し待ってから一時フォルダを削除する
            let dir = prepared.cleanupDirectory
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                MediaShareFile.cleanup(dir)
            }
        }
        if let popover = activity.popoverPresentationController {
            popover.sourceView = host.view
            popover.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        host.present(activity, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
        var current = window?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
}
