import Foundation

/// 端末固有の小さな JSON ファイルを、親ディレクトリの作成を含めて原子的に読み書きする共通ヘルパー。
enum AtomicJsonFile {
    static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = (try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)) ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("FavecusPlayer", isDirectory: true)
    }

    static func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(type, from: data)
    }

    static func readOptional<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        try? read(type, from: url)
    }

    static func write<T: Encodable>(_ value: T, to url: URL, backup: Bool = false, fileManager: FileManager = .default) throws {
        let data = try JSONEncoder().encode(value)
        try writeData(data, to: url, backup: backup, fileManager: fileManager)
    }

    static func writeData(_ data: Data, to url: URL, backup: Bool = false, fileManager: FileManager = .default) throws {
        let dir = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        if backup, fileManager.fileExists(atPath: url.path) {
            let bak = url.appendingPathExtension("bak")
            let tmpBak = dir.appendingPathComponent(".\(url.lastPathComponent).bak.tmp-\(UUID().uuidString.prefix(8))")
            try? fileManager.removeItem(at: tmpBak)
            if (try? fileManager.copyItem(at: url, to: tmpBak)) != nil {
                if fileManager.fileExists(atPath: bak.path) {
                    _ = try? fileManager.replaceItemAt(bak, withItemAt: tmpBak)
                } else {
                    try? fileManager.moveItem(at: tmpBak, to: bak)
                }
                try? fileManager.removeItem(at: tmpBak)
            }
        }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func writeJSONObject(_ object: Any, to url: URL, backup: Bool = false, fileManager: FileManager = .default) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        try writeData(data, to: url, backup: backup, fileManager: fileManager)
    }

    /// 破損ファイルは別名へ退避し、可能なら .bak から復元する保護読み込み。一時I/Oエラーでは原本を動かさない。
    static func readProtected<T: Decodable>(_ type: T.Type, from url: URL, validate: ((T) -> Bool)? = nil, fileManager: FileManager = .default) -> T? {
        let bak = url.appendingPathExtension("bak")
        let decode: (URL) -> (value: T?, data: Data?, permanentFailure: Bool) = { target in
            guard fileManager.fileExists(atPath: target.path) else { return (nil, nil, false) }
            do {
                let data = try Data(contentsOf: target)
                let decoded = try JSONDecoder().decode(type, from: data)
                if let validate, !validate(decoded) { return (nil, nil, true) }
                return (decoded, data, false)
            } catch let err as DecodingError {
                _ = err
                return (nil, nil, true)
            } catch {
                // ファイル実体の読み取り自体が一時I/Oエラーなら退避・上書きしない
                return (nil, nil, false)
            }
        }
        let main = decode(url)
        if let value = main.value { return value }
        if main.permanentFailure {
            let baseName = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension.isEmpty ? "json" : url.pathExtension
            let aside = url.deletingLastPathComponent().appendingPathComponent("\(baseName).damaged-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).\(ext)")
            _ = try? fileManager.moveItem(at: url, to: aside)
        } else if fileManager.fileExists(atPath: url.path) {
            return nil
        }
        let fallback = decode(bak)
        if let recovered = fallback.value {
            if let raw = fallback.data {
                try? writeData(raw, to: url, backup: false, fileManager: fileManager)
            }
            return recovered
        }
        return nil
    }
}
