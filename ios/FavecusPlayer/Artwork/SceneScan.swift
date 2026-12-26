import AVFoundation
import CoreGraphics
import Foundation
import Vision

/// 動画の場面と今の画像を調べ、サムネイルにするものを決める（PC版 src/core/media/scene-scan.cjs と同じ流れ）。
/// 選び方の規則は ThumbnailRule。動画・画像のファイルは、読むだけで書き換えない。
/// 動画の読み取り・判別・実写の顔（Vision）は、終わるまでスレッドを止める。並行処理の共有スレッドをふさがないよう、すべて専用の列で1件ずつ行う。
enum SceneScan {
    private static let faceNeighbors = 5           // 信用するアニメの顔の一致数
    private static let scanSide = 640              // 場面を調べるときに動画を読む大きさ（長辺）。実写の顔も、この大きさで探す
    private static let wholeSeconds = 900.0, headSeconds = 240.0, tailSeconds = 120.0, windows = 40, windowSeconds = 4.0 // 長い動画は、最初・最後と、その間の一部だけを調べる
    private static let coverHeld = 9.0             // 今の画像は、長く出ていた場面と同じに扱う
    private static let queue = DispatchQueue(label: "dev.favecus.player.scene-scan", qos: .utility, autoreleaseFrequency: .workItem)

    /// 読み取れる動画。turn：表示するときに時計回りに回す角度（ラジアン）。
    struct Video { var asset: AVURLAsset, track: AVAssetTrack, size: CGSize, turn: Double, duration: Double }

    /// 調べる部分。offset：配信から取得した一部分（1区間だけのファイル）のとき、その始まりの、動画全体の中での時刻。保存した動画なら nil。
    struct Source {
        var video: Video
        var start = 0.0
        var length: Double?
        var offset: Double?
    }

    /// 決めた結果。scene：動画の場面を使うとき、その時刻と、切り抜く範囲（切り抜かなければ nil）。場面を使わず、今の画像のままでよいときは nil。
    struct Choice: Equatable {
        struct Scene: Equatable { var seconds: Double, crop: [Double]? }
        var found: ThumbnailRule.Found?
        var scene: Scene?
        var flat = false     // 今の画像が、ない・不良
        var scanned = false  // 動画を調べ終えた
    }

    private final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    private static func run<T>(_ work: @escaping (Stop) -> T) async -> T {
        let stop = Stop()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in queue.async { continuation.resume(returning: work(stop)) } }
        } onCancel: { stop.set() }
    }

    // MARK: 使う側の入口

    /// 映像がない・読めないファイルは nil。
    static func open(_ file: URL) async -> Video? {
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform), size.width >= 1, size.height >= 1 else { return nil }
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        return Video(asset: asset, track: track, size: size, turn: Double(atan2(transform.b, transform.a)), duration: duration.isFinite ? duration : 0)
    }

    /// 保存した動画のうち、調べる部分。ふつうの長さなら全部。
    static func parts(of video: Video) -> [Source] {
        let duration = video.duration
        guard duration > wholeSeconds else { return [Source(video: video)] }
        let step = (duration - headSeconds - tailSeconds) / Double(windows)
        return [Source(video: video, length: headSeconds)]
            + (0..<windows).map { Source(video: video, start: headSeconds + step * (Double($0) + 0.5), length: windowSeconds) }
            + [Source(video: video, start: duration - tailSeconds)]
    }

    /// image：今の画像。official：それが、公開されている動画のサムネイルのとき true。sources：調べる動画（なければ空）。中止されたときは nil。
    static func choose(image: CGImage?, official: Bool, sources: [Source] = []) async -> Choice? {
        await run { stop in decide(image: image, official: official, sources: sources, stop: stop) }
    }

    /// 1つの場面を、長辺 side 以下で取り出す。crop：切り抜く範囲（画面に対する割合）。
    static func frame(in sources: [Source], at seconds: Double, side: Int, crop: [Double]? = nil) async -> CGImage? {
        await run { stop in frameNow(in: sources, at: seconds, side: side, stop: stop).flatMap { cropped($0, crop) } }
    }

    /// 2枚の画像が、同じ場面のものか（高画質で取り直した画像の確認用）。
    static func isSameScene(_ a: CGImage, _ b: CGImage) async -> Bool {
        await run { _ in
            guard let a = Small(a), let b = Small(b) else { return false }
            return ThumbnailRule.samePrint(a.print(), b.print())
        }
    }

    // MARK: 画像

    /// 比率を保って 320×180 に収めた画像（RGBA）。
    private struct Small {
        var rgba: [UInt8], width: Int, height: Int
        var isWide: Bool { width == SceneShots.width && height == SceneShots.height }

        /// turn：時計回りに回す角度（ラジアン）。90度ごと。
        init?(_ image: CGImage, turn: Double = 0) {
            let quarter = Int((turn / (.pi / 2)).rounded()), sideways = quarter % 2 != 0
            let w = Double(sideways ? image.height : image.width), h = Double(sideways ? image.width : image.height)
            guard w >= 1, h >= 1 else { return nil }
            let scale = min(Double(SceneShots.width) / w, Double(SceneShots.height) / h)
            width = min(SceneShots.width, max(2, Int((w * scale / 2).rounded()) * 2))
            height = min(SceneShots.height, max(2, Int((h * scale / 2).rounded()) * 2))
            rgba = [UInt8](repeating: 0, count: width * height * 4)
            let size = CGSize(width: width, height: height)
            let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: Int(size.width) * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.interpolationQuality = .medium
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.rotate(by: -CGFloat(quarter) * .pi / 2)
                let drawnSize = sideways ? CGSize(width: size.height, height: size.width) : size
                context.draw(image, in: CGRect(x: -drawnSize.width / 2, y: -drawnSize.height / 2, width: drawnSize.width, height: drawnSize.height))
                return true
            }
            guard drawn else { return nil }
        }

        /// 中央に置いて黒で埋めた、320×180の画像。
        var padded: [UInt8] {
            if isWide { return rgba }
            var out = [UInt8](repeating: 0, count: SceneShots.width * SceneShots.height * 4)
            for alpha in stride(from: 3, to: out.count, by: 4) { out[alpha] = 255 }
            let left = (SceneShots.width - width) / 2, top = (SceneShots.height - height) / 2
            for y in 0..<height {
                let to = ((top + y) * SceneShots.width + left) * 4
                out.replaceSubrange(to..<(to + width * 4), with: rgba[(y * width * 4)..<((y + 1) * width * 4)])
            }
            return out
        }

        func print() -> [Double] { ThumbnailRule.picturePrint(rgba: rgba, width: width, height: height) }
    }

    private static func cropped(_ image: CGImage, _ crop: [Double]?) -> CGImage? {
        guard let crop, crop.count == 4 else { return image }
        let w = Double(image.width), h = Double(image.height)
        let area = CGRect(x: (crop[0] * w).rounded(), y: (crop[1] * h).rounded(), width: (crop[2] * w).rounded(), height: (crop[3] * h).rounded())
        return image.cropping(to: area)
    }

    // MARK: 動画の読み取り

    private enum End { case done, stopped, failed(interrupted: Bool) }

    /// 動画を順に読み、1コマずつ、その時刻（秒）とともに渡す。each が false を返したら終える。
    private static func read(_ video: Video, from start: Double, length: Double?, side: Int, stop: Stop, each: (CVPixelBuffer, Double) -> Bool) -> End {
        guard let reader = try? AVAssetReader(asset: video.asset) else { return .failed(interrupted: false) }
        if start > 0 || length != nil {
            reader.timeRange = CMTimeRange(start: CMTime(seconds: max(0, start), preferredTimescale: 90000), duration: length.map { CMTime(seconds: $0, preferredTimescale: 90000) } ?? .positiveInfinity)
        }
        var settings: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        let scale = Double(side) / Double(max(video.size.width, video.size.height))
        if scale < 1 {
            settings[kCVPixelBufferWidthKey as String] = max(2, Int((Double(video.size.width) * scale / 2).rounded()) * 2)
            settings[kCVPixelBufferHeightKey as String] = max(2, Int((Double(video.size.height) * scale / 2).rounded()) * 2)
        }
        let output = AVAssetReaderTrackOutput(track: video.track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return .failed(interrupted: false) }
        reader.add(output)
        func failure() -> End { .failed(interrupted: isInterruption(reader.error)) }
        guard reader.startReading() else { return failure() }
        while !stop.isSet {
            let goesOn: Bool? = autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return nil }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                guard let buffer = CMSampleBufferGetImageBuffer(sample), time.isNumeric else { return true }
                return each(buffer, time.seconds)
            }
            guard let goesOn else { return reader.status == .completed ? .done : failure() }
            if !goesOn { reader.cancelReading(); return .done }
        }
        reader.cancelReading()
        return .stopped
    }

    /// 画面を閉じた・ほかの処理に映像の読み取りを取られたなど、待てば読めるようになる失敗か。
    private static func isInterruption(_ error: Error?) -> Bool {
        let codes: [AVError.Code] = [.operationInterrupted, .decoderTemporarilyUnavailable, .mediaServicesWereReset]
        return (error as? AVError).map { codes.contains($0.code) } ?? false
    }

    private static func image(_ buffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), let provider = CGDataProvider(data: Data(bytes: base, count: row * height) as CFData) else { return nil }
        return CGImage(width: CVPixelBufferGetWidth(buffer), height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    private enum ScanResult {
        case done(shots: [SceneShots.Shot], wide: Bool)
        case unreadable
        case interrupted
    }

    /// 動画を最初から最後まで読み、場面に分ける。中断されたときは interrupted、1コマも読めないときは unreadable。wide：黒い余白を足していない、16:9の動画。
    /// 一定の間隔ごとに、その時刻に出ていたコマ（その時刻以前の最後のコマ）を調べる。場面の時刻は、調べたコマそのものの時刻にする。1コマでもずれると、切り替わったあとの別の場面を画像にしてしまう。
    private static func scan(_ sources: [Source], stop: Stop) -> ScanResult {
        var shots = SceneShots(), times: [Double] = [], wide = true
        let step = 1 / Double(SceneShots.framesPerSecond)
        for source in sources {
            let before = times.count
            shots.startPart()
            var first: Double?, tick = 0.0, shown: (buffer: CVPixelBuffer, seconds: Double, frame: [UInt8]?)?
            /// 出ているコマを、tick の時刻のコマとして渡す。
            func add() {
                defer { tick += step }
                guard let now = shown else { return }
                if now.frame == nil {
                    guard let picture = image(now.buffer), let small = Small(picture, turn: source.video.turn) else { return }
                    shown?.frame = small.padded
                    wide = wide && small.isWide
                }
                guard let frame = shown?.frame else { return }
                shots.add(frame, at: tick)
                times.append(now.seconds)
            }
            let end = read(source.video, from: source.start, length: source.length, side: scanSide, stop: stop) { buffer, time in
                let base = first ?? time, seconds = source.offset.map { $0 + time - base } ?? time
                if first == nil { tick = ((seconds - 0.001) / step).rounded(.up) * step }
                first = base
                while shown != nil, tick < seconds - 0.001, !stop.isSet { add() }
                shown = (buffer, seconds, nil)
                return true
            }
            switch end {
            case .done, .failed(interrupted: false): break // 一部だけ読めなかったときは、読めた場面から選ぶ
            case .stopped, .failed(interrupted: true): return .interrupted
            }
            if let shown {
                if times.count == before { add() }
                if source.offset == nil {
                    let last = min(source.video.duration, source.start + (source.length ?? .infinity))
                    while tick < last - 0.001, !stop.isSet { add() } // 最後のコマが出たままの間
                } else {
                    while tick <= shown.seconds + 0.001, !stop.isSet { add() } // 0.5秒境界の末尾コマも落とさない
                }
            }
            if stop.isSet { return .interrupted }
        }
        guard !times.isEmpty else { return .unreadable }
        return .done(shots: shots.finish().map { shot in var shot = shot; shot.seconds = times[shot.index]; return shot }, wide: wide)
    }

    private static func frameNow(in sources: [Source], at seconds: Double, side: Int, stop: Stop) -> CGImage? {
        guard let source = sources.last(where: { ($0.offset ?? 0) <= seconds + 0.001 }) ?? sources.first else { return nil }
        var first: Double?, found: CGImage?, last: CVPixelBuffer?
        _ = read(source.video, from: source.offset == nil ? seconds - 0.5 : 0, length: nil, side: side, stop: stop) { buffer, time in
            let base = first ?? time
            first = base
            guard (source.offset.map { $0 + time - base } ?? time) >= seconds - 0.002 else { last = buffer; return true }
            found = image(buffer)
            return false
        }
        guard !stop.isSet, let picture = found ?? last.flatMap(image) else { return nil }
        return upright(picture, turn: source.video.turn)
    }

    /// 縦向きに撮った動画などの、表示する向きの画像。
    private static func upright(_ image: CGImage, turn: Double) -> CGImage? {
        let quarter = Int((turn / (.pi / 2)).rounded())
        guard quarter % 4 != 0 else { return image }
        let sideways = quarter % 2 != 0, width = sideways ? image.height : image.width, height = sideways ? image.width : image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(quarter) * .pi / 2)
        context.draw(image, in: CGRect(x: -CGFloat(image.width) / 2, y: -CGFloat(image.height) / 2, width: CGFloat(image.width), height: CGFloat(image.height)))
        return context.makeImage()
    }

    // MARK: 判断

    /// 詳しく調べて点を付ける。held：出ていた秒数。
    private static func judge(_ frame: [UInt8], held: Double) -> ThumbnailRule.Score {
        guard let result = SceneNet.shared?.score(SceneNet.shrink(frame)) else { return ThumbnailRule.Score() }
        let detail = SceneShots.detail(frame), faces = AnimeFaceDetector.detectFaces(rgba: frame, width: SceneShots.width, height: SceneShots.height)
        return ThumbnailRule.score(title: result.title, brand: result.brand, person: result.person, held: held, sharp: detail.sharp, lyric: detail.lyric, face: AnimeFaceDetector.faceBonus(for: faces.filter { $0.neighbors >= faceNeighbors }))
    }

    /// 実写の顔（Vision）の点数。見つからない・使えないときは 0。
    private static func realFace(in image: CGImage) -> Double {
        let request = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return 0 }
        return (request.results ?? []).map { ThumbnailRule.realFaceBonus(width: Double($0.boundingBox.width), centerX: Double($0.boundingBox.midX)) }.max() ?? 0
    }

    private static func decide(image: CGImage?, official: Bool, sources: [Source], stop: Stop) -> Choice? {
        let picture = image.flatMap { Small($0) }
        var cover: ThumbnailRule.Look?
        if let picture {
            let frame = picture.padded, look = ArtworkStore.frameQuality(frame: frame)
            cover = ThumbnailRule.Look(score: judge(frame, held: coverHeld), flat: look.flat, quality: look.score, official: official)
        }
        var shots: [SceneShots.Shot] = [], wide = false, scanned = false
        if !sources.isEmpty {
            switch scan(sources, stop: stop) {
            case .done(let found, let isWide): shots = found; wide = isWide; scanned = true
            case .unreadable: break
            case .interrupted: return nil
            }
        }
        if stop.isSet { return nil }

        var glances: [ThumbnailRule.Glance] = []
        for shot in shots {
            if stop.isSet { return nil }
            let seen = SceneNet.shared?.glance(SceneNet.shrink(shot.frame))
            glances.append(ThumbnailRule.Glance(title: seen?.title ?? 0, brand: seen?.brand ?? 0, person: seen?.person ?? 0, held: shot.held, lyric: SceneShots.lyricAmount(shot.frame)))
        }
        var scenes = shots.map { _ in ThumbnailRule.Look() }
        let coverPrint = picture?.print(), aspect = picture.map { Double($0.width) / Double($0.height) }
        for index in ThumbnailRule.shortlist(glances) {
            if stop.isSet { return nil }
            scenes[index].score = judge(shots[index].frame, held: shots[index].held)
            scenes[index].same = coverPrint.map { ThumbnailRule.samePrint($0, ThumbnailRule.picturePrint(rgba: shots[index].frame, width: SceneShots.width, height: SceneShots.height, aspect: aspect)) } ?? false
        }
        // 題名も人物も見つからないときだけ、実写の顔と、見栄えの点数を調べる。
        if max(cover?.score.total ?? 0, scenes.map(\.score.total).max() ?? 0) < ThumbnailRule.clear {
            for index in scenes.indices { let look = ArtworkStore.frameQuality(frame: shots[index].frame); scenes[index].flat = look.flat; scenes[index].quality = look.score }
            if let image, cover?.flat == false { cover?.real = realFace(in: image) }
            if (cover?.real ?? 0) == 0 {
                let usable = scenes.indices.filter { !scenes[$0].flat }, step = max(1, Double(usable.count) / Double(ThumbnailRule.realFaceScenes))
                for at in stride(from: 0, to: Double(usable.count), by: step) {
                    if stop.isSet { return nil }
                    let index = usable[Int(at)]
                    if let large = frameNow(in: sources, at: shots[index].seconds, side: scanSide, stop: stop) { scenes[index].real = realFace(in: large) }
                }
            }
        }
        if stop.isSet { return nil }
        let pick = ThumbnailRule.pick(cover: cover, scenes: scenes)
        var choice = Choice(found: pick.found, flat: cover?.flat ?? true, scanned: scanned)
        if case .scene(let index) = pick.use {
            let crop = wide && ThumbnailRule.isLogoOnly(scenes[index].score) ? SceneShots.logoCrop(shots[index].frame) : nil
            choice.scene = Choice.Scene(seconds: shots[index].seconds, crop: crop)
        }
        return choice
    }
}
