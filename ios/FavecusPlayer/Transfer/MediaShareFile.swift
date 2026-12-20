import SwiftUI
import AVFoundation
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
        // 4バイト絵文字や結合文字でも APFS の 255 バイト上限を超えないよう UTF-8 バイト長で丸める。
        let maxUTF8Bytes = max(16, 240 - ext.utf8.count - 1)
        if trimmed.utf8.count > maxUTF8Bytes {
            var limited = ""
            var byteCount = 0
            for ch in trimmed {
                let len = String(ch).utf8.count
                if byteCount + len > maxUTF8Bytes { break }
                limited.append(ch)
                byteCount += len
            }
            trimmed = limited.trimmingCharacters(in: Self.trimChars)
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
        do { try fm.copyItem(at: source, to: dest) } catch { cleanup(dir); throw error }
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

struct ShareChoice: Identifiable {
    let id = UUID()
    let label: String
    let source: URL
    var extractAudio = false

    static func choices(video: URL?, audio: URL?) -> [ShareChoice] {
        var result: [ShareChoice] = []
        if let video { result.append(ShareChoice(label: "動画", source: video)) }
        if let source = audio ?? video { result.append(ShareChoice(label: "音声", source: source, extractAudio: audio == nil)) }
        return result
    }

    func prepare(title: String, baseTempDirectory: URL = FileManager.default.temporaryDirectory) async throws -> MediaShareFile.Prepared {
        let sourceURL = source
        if !extractAudio {
            // 大容量ファイルのコピーでUIスレッドを止めないようバックグラウンドで実行する。
            let prepared = try await Task.detached(priority: .userInitiated) {
                try MediaShareFile.prepare(source: sourceURL, title: title, baseTempDirectory: baseTempDirectory)
            }.value
            if Task.isCancelled {
                MediaShareFile.cleanup(prepared.cleanupDirectory)
                throw CancellationError()
            }
            return prepared
        }
        try Task.checkCancellation()
        await Task.detached(priority: .utility) {
            MediaShareFile.cleanupStale(in: baseTempDirectory)
        }.value
        try Task.checkCancellation()
        let asset = AVURLAsset(url: sourceURL)
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw CocoaError(.fileReadUnknown)
        }
        nonisolated(unsafe) let session = exportSession
        let dir = baseTempDirectory.appendingPathComponent(MediaShareFile.tempFolderName, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(MediaShareFile.sanitizedFileName(title: title, fallbackName: "audio", pathExtension: "m4a"))
        session.outputURL = url
        session.outputFileType = .m4a
        let gate = ExportCancelGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard gate.beginIfActive() else {
                    continuation.resume()
                    return
                }
                session.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            if gate.markCancelledAndShouldAbort() { session.cancelExport() }
        }
        if Task.isCancelled || session.status == .cancelled {
            MediaShareFile.cleanup(dir)
            throw CancellationError()
        }
        guard session.status == .completed else {
            MediaShareFile.cleanup(dir)
            throw session.error ?? CocoaError(.fileWriteUnknown)
        }
        return .init(fileURL: url, cleanupDirectory: dir)
    }
}

extension MediaShareFile.Prepared: Identifiable {
    var id: URL { fileURL }
}

/// 表示中の曲メニューから直接開く。閉じかけの別の画面を探索しない。
struct MediaShareSheet: UIViewControllerRepresentable {
    let item: MediaShareFile.Prepared
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [item.fileURL], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
