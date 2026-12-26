import Foundation
import UIKit

// サムネイルにする画像の決定（表紙の取得と、高画質の場面の取り出し）、画像の見栄えの判定。画像と動画の調べ方は SceneScan。
// 本体（ArtworkStore.swift）から分けたもの。
extension ArtworkStore {
    // MARK: サムネイルの決定（規則は ThumbnailRule）

    /// 今の規則で決めた結果（artwork-state.json に、曲ごとに残す）。scanned：動画の中まで調べた。published：今の画像が、公開されているサムネイル。
    /// wait：公開されているサムネイルを、まだ確かめられていない。
    /// rough：高画質の配信を取得できず、手元の画質で作った場面の時刻（秒）。crop：その場面を切り抜く範囲。あとで裏で取り直す。
    /// view：今の画像がどの場面か（SharedCover。分からなければ nil）。declined：ほかの端末が選んだ場面のうち、この端末では使えないと分かったもの。
    struct Pick: Codable, Equatable, Sendable {
        var rule = ThumbnailRule.version
        var found: ThumbnailRule.Found?
        var scanned = false
        var probed: Bool?
        var published: Bool?
        var wait: Bool?
        var rough: Double?
        var crop: [Double]?
        var view: SharedCover.View?
        var declined: SharedCover.View?

        /// 今の画像がどの場面か。view を残していなかった版の記録は、残っている印から分かるものだけ。
        var currentView: SharedCover.View? {
            view ?? rough.map { SharedCover.View(seconds: $0, crop: crop) } ?? (published == true ? .cover : nil)
        }
    }

    /// 選んだ1場面だけを取り出す高画質の配信の、問い合わせの結果。later：今は取得できない。
    enum SceneStream: Sendable {
        case stream(ThumbnailVideoStream)
        case unavailable
        case later
    }

    /// サムネイルを決める材料。
    struct ThumbnailRequest: Sendable {
        var coverURL: String?                    // 公開されている動画のサムネイル（これから取得する）
        var official: UIImage?                   // 同じもの（取得済み）
        var coverGone = false                    // 公開されているサムネイルは、待っても使えないと確かめた（複数パートの曲・削除された動画など）
        var file: URL?                           // 保存した動画
        var duration = 0.0
        var height = 0                           // 保存した動画の画質
        var probeVideo: ThumbnailVideoStream?    // 音声だけの保存で、場面を調べる最も低い画質の配信
        var thumbnailVideo: ThumbnailVideoStream? // 選んだ1場面だけを取り出す高画質の配信
        var referer: String?
        var wait = false
        var sceneStream: (@Sendable () async -> SceneStream)? // thumbnailVideo がまだ分からないとき、場面を選んだあとで問い合わせる
        var sceneFetched: (@Sendable (_ failed: Bool, _ refused: Bool) async -> Void)? // 高画質の配信から取得した結果の知らせ
        var scenesOff = false                    // 制限の応答があったため、高画質の配信から取得しない
        var old: Pick?                           // 今の画像を決めた結果（choose が入れる）
        var shared: SharedCover.Decision?        // ほかの端末が選んだ、まだこの曲に反映していない決定（choose が入れる）
        var lastTry = false                      // shared の場面を保存した動画から取り出せなければ、あきらめて自分で選ぶ
        var sharpens: Pick?                      // 決め終えた場面（rough）の、高画質の画像だけを取り直す（thumbnailVideo がなければ、保存した動画から）
    }

    /// これ以上の画質で保存した動画は、保存したファイルから取り出す。
    nonisolated static let sharpHeight = 1080

    /// 決めた結果。image が nil なら、今の画像のまま。refused：配信先から制限の応答があった（この一括保存の残りでは、場面を取得しない）。
    struct Decision: Sendable {
        var image: UIImage?
        var pick: Pick
        var refused = false
        var adopted = false   // ほかの端末が選んだ決定に合わせた
        var postponed = false // ほかの端末と同じ画像を、今は用意できない。画像も結果も変えず、次の起動でもう一度試す
    }

    /// 公開されているサムネイル。wait：まだ確かめられていない。gone：待っても使えない。
    private struct Cover { var image: UIImage?, wait = false, gone = false, refused = false }

    nonisolated private static func loadCover(_ request: ThumbnailRequest, configuration: URLSessionConfiguration) async -> Cover {
        guard request.official == nil, let raw = request.coverURL else { return Cover(image: request.official, wait: request.wait, gone: request.coverGone) }
        switch await downloadCover(raw, configuration: configuration) {
        case .image(let image): return Cover(image: image, wait: request.wait)
        case .unusable: return Cover(wait: request.wait, gone: true)
        case .failed(let refused): return Cover(wait: true, refused: refused)
        }
    }

    private enum Adoption {
        case decided(Decision)
        case later(refused: Bool)    // 今は同じ画像を用意できない
        case unusable(refused: Bool) // この端末では、同じ画像を用意できない
        case failed                  // 中止・読み取りの失敗
    }

    /// 材料から、サムネイルにする画像を決める。中止されたとき・選んだ場面を取り出せないときは nil（今の画像を変えない）。
    nonisolated static func decide(_ request: ThumbnailRequest, current files: [URL], configuration: URLSessionConfiguration) async -> Decision? {
        let current = files.lazy.compactMap { UIImage(contentsOfFile: $0.path) }.first
        if let pick = request.sharpens { return await sharpen(pick, request: request, current: current, configuration: configuration) }
        var material: Cover?, refused = false, declined = request.old?.declined
        if let shared = request.shared {
            if shared.view == .cover { material = await loadCover(request, configuration: configuration) }
            switch await adopt(shared, request: request, current: current, cover: material, configuration: configuration) {
            case .decided(let decision): return decision
            case .failed: return nil
            case .later(let stop):
                if current != nil { return Decision(pick: request.old ?? Pick(), refused: stop, postponed: true) }
                refused = stop // 画像がまだないので、今は自分で選んでおく
            case .unusable(let stop):
                if var pick = request.old, current != nil, pick.rule == ThumbnailRule.version, pick.scanned || request.file == nil {
                    pick.declined = shared.view
                    return Decision(pick: pick, refused: stop)
                }
                refused = stop; declined = shared.view
            }
        }
        if material == nil { material = await loadCover(request, configuration: configuration) }
        if Task.isCancelled { return nil }
        let official = material?.image, wait = material?.wait == true, keepsPublished = request.old?.published == true
        refused = refused || material?.refused == true
        // 動画を保存した曲は、いつも動画の中まで調べる。音声だけの曲は、表紙で題名も人物も分からないときだけ、配信から数か所を取得して調べる
        let cover = (official ?? current)?.cgImage, isOfficial = official != nil || keepsPublished
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-scenes-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var sources: [SceneScan.Source] = []
        if let file = request.file, let video = await SceneScan.open(file) { sources = SceneScan.parts(of: video) }
        guard var choice = await SceneScan.choose(image: cover, official: isOfficial, sources: sources) else { return nil }
        let scanned = choice.scanned
        var probed = false
        if request.file == nil, choice.found == nil, !refused, let stream = request.probeVideo ?? request.thumbnailVideo {
            let clips = await DashFrameFetcher.fetchClips(stream: stream, referer: request.referer, times: ThumbnailRule.probeTimes(duration: request.duration), folder: folder, configuration: configuration)
            refused = clips.refused
            if !clips.failed { probed = true }
            for clip in clips.items { if let video = await SceneScan.open(clip.file) { sources.append(SceneScan.Source(video: video, offset: clip.start)) } }
            if !sources.isEmpty {
                guard let again = await SceneScan.choose(image: cover, official: isOfficial, sources: sources) else { return nil }
                choice = again
            }
        }
        if Task.isCancelled { return nil }
        var result = Pick(found: choice.found, scanned: scanned, probed: probed ? true : nil, wait: wait ? true : nil, declined: declined)

        if let scene = choice.scene {
            guard let local = await SceneScan.frame(in: sources, at: scene.seconds, side: Int(maxSavedSide), crop: scene.crop) else { return nil }
            let better = await sharper(scene, local: local, request: request, refused: refused, configuration: configuration)
            if Task.isCancelled { return nil }
            result.view = SharedCover.View(seconds: scene.seconds, crop: scene.crop)
            if better.image == nil, better.later { result.rough = scene.seconds; result.crop = scene.crop }
            return Decision(image: UIImage(cgImage: better.image ?? local), pick: result, refused: better.refused)
        }
        guard let published = official else { return Decision(image: nil, pick: result, refused: refused) }
        // 取り直した表紙にも動画の中にも、題名も人物も見つからないとき：表紙が不良か、今の画像で分かるなら、今の画像を残す
        if choice.found == nil, let current {
            if choice.flat { return Decision(image: nil, pick: result, refused: refused) }
            guard let kept = await SceneScan.choose(image: current.cgImage, official: keepsPublished) else { return nil }
            if let found = kept.found {
                result.found = found
                return Decision(image: nil, pick: result, refused: refused)
            }
        }
        result.published = true; result.view = .cover
        return Decision(image: published, pick: result, refused: refused)
    }

    /// ほかの端末が選んだ決定（shared）と同じ画像にする。動画の中は調べない。
    nonisolated private static func adopt(_ shared: SharedCover.Decision, request: ThumbnailRequest, current: UIImage?, cover: Cover?, configuration: URLSessionConfiguration) async -> Adoption {
        var pick = Pick(scanned: shared.grade == 1, view: shared.view)
        if var old = request.old, current != nil, old.rule > 0, old.currentView == shared.view { // すでに同じ画像（rule 0 は、選び直しを求められた曲）
            old.rule = ThumbnailRule.version; old.scanned = pick.scanned; old.wait = nil
            return .decided(Decision(pick: old, adopted: true))
        }
        guard let scene = shared.view.scene else {
            pick.published = true
            if let image = cover?.image { return .decided(Decision(image: image, pick: pick, adopted: true)) }
            if current != nil, request.old?.published == true { return .decided(Decision(pick: pick, adopted: true)) }
            return cover?.gone == true ? .unusable(refused: false) : .later(refused: cover?.refused == true)
        }
        var local: CGImage?
        if let file = request.file {
            if let video = await SceneScan.open(file) {
                if video.duration > 0, scene.seconds > video.duration + 1 { return .unusable(refused: false) } // 長さの違う動画
                local = await SceneScan.frame(in: [SceneScan.Source(video: video)], at: scene.seconds, side: Int(maxSavedSide), crop: scene.crop)
            }
            if Task.isCancelled { return .failed }
            if local == nil {
                // 画面を閉じたための失敗は、使えないとは限らない
                guard request.lastTry, await MainActor.run(body: { UIApplication.shared.applicationState == .active }) else { return current == nil ? .later(refused: false) : .failed }
                return .unusable(refused: false)
            }
        }
        let better = await sharper(scene, local: local, request: request, refused: false, configuration: configuration)
        if Task.isCancelled { return .failed }
        guard let image = better.image ?? local else { return better.later ? .later(refused: better.refused) : .unusable(refused: better.refused) }
        if better.image == nil, better.later { pick.rough = scene.seconds; pick.crop = scene.crop }
        return .decided(Decision(image: UIImage(cgImage: image), pick: pick, refused: better.refused, adopted: true))
    }

    /// 選んだ1場面だけを、手元の画質より高画質な配信から取り出す。local：手元の画質の、同じ場面の画像（なければ nil。配信の画像を、確かめずに使う）。
    /// later：今は取得できない（あとで取り直せる）。image も later もなければ、高画質の配信がない。
    nonisolated private static func sharper(_ scene: SceneScan.Choice.Scene, local: CGImage?, request: ThumbnailRequest, refused: Bool, configuration: URLSessionConfiguration) async -> (image: CGImage?, later: Bool, refused: Bool) {
        if local != nil, request.file != nil, request.height >= sharpHeight { return (nil, false, refused) }
        var stream = request.thumbnailVideo ?? (local == nil ? request.probeVideo : nil)
        var later = request.scenesOff || (refused && stream != nil)
        if !later, stream == nil, local == nil || request.file != nil {
            if let ask = request.sceneStream {
                switch await ask() {
                case .stream(let found): stream = found
                case .unavailable: break
                case .later: later = true
                }
            } else if local == nil { later = true } // 配信を問い合わせられない（曲を追加したときなど）
        }
        let height = local == nil ? -1 : request.file != nil ? request.height : request.probeVideo?.height ?? Int.max
        guard !later, let stream, stream.height > height else { return (nil, later, refused) }
        let found = await highQualityFrame(stream, scene: scene, reference: local, referer: request.referer, configuration: configuration)
        await request.sceneFetched?(found.failed, found.refused)
        return (found.image, found.failed, refused || found.refused)
    }

    /// 決め終えた場面の画像だけを、高画質の配信から取り直す。取得できなければ、今の画像と印を残す。
    /// 高画質の配信がなければ、保存した動画から同じ場面を作り直す（あとから動画を保存した曲は、そのほうが高画質なこともある）。
    nonisolated private static func sharpen(_ pick: Pick, request: ThumbnailRequest, current: UIImage?, configuration: URLSessionConfiguration) async -> Decision? {
        guard let seconds = pick.rough else { return nil }
        let scene = SceneScan.Choice.Scene(seconds: seconds, crop: pick.crop)
        var result = pick, local: CGImage?
        result.rough = nil; result.crop = nil
        if let file = request.file, let video = await SceneScan.open(file) { local = await SceneScan.frame(in: [SceneScan.Source(video: video)], at: seconds, side: Int(maxSavedSide), crop: pick.crop) }
        guard let stream = request.thumbnailVideo else {
            guard let local, !Task.isCancelled else { return nil }
            return Decision(image: UIImage(cgImage: local), pick: result)
        }
        guard let reference = local ?? current?.cgImage else { return nil }
        let found = await highQualityFrame(stream, scene: scene, reference: reference, referer: request.referer, configuration: configuration)
        await request.sceneFetched?(found.failed, found.refused)
        if Task.isCancelled { return nil }
        if found.failed { return Decision(image: nil, pick: pick, refused: found.refused) }
        return Decision(image: (found.image ?? local).map { UIImage(cgImage: $0) }, pick: result, refused: found.refused)
    }

    /// 高画質の配信から1場面を取り出す。reference（手元の画質の、同じ時刻・同じ範囲の画像）があれば、同じ場面だと確かめられたときだけ使う。failed：取得できなかった（あとで取り直せる）。
    nonisolated private static func highQualityFrame(_ stream: ThumbnailVideoStream, scene: SceneScan.Choice.Scene, reference: CGImage?, referer: String?, configuration: URLSessionConfiguration) async -> (image: CGImage?, refused: Bool, failed: Bool) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-scenes-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let clips = await DashFrameFetcher.fetchClips(stream: stream, referer: referer, times: [scene.seconds], folder: folder, configuration: configuration)
        guard let clip = clips.items.first, let video = await SceneScan.open(clip.file) else { return (nil, clips.refused, clips.failed) }
        guard let image = await SceneScan.frame(in: [SceneScan.Source(video: video, offset: clip.start)], at: scene.seconds, side: Int(maxSavedSide), crop: scene.crop) else { return (nil, clips.refused, false) }
        if let reference, !(await SceneScan.isSameScene(image, reference)) { return (nil, clips.refused, false) }
        return (image, clips.refused, false)
    }

    /// 一色・極端な暗転・白飛び・ぼかし・クレジット画面・レターボックスを考慮した見栄えスコア（PC版 FrameQuality と同一規則）。
    /// frame：320×180（SceneShots の大きさ）のRGBA。64×36に縮めて調べる。
    nonisolated static func frameQuality(frame: [UInt8]) -> (flat: Bool, score: Double) {
        let width = 64, height = 36, block = SceneShots.width / width, count = width * height
        var rgba = [UInt8](repeating: 255, count: count * 4)
        frame.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                for x in 0..<width {
                    var r = 0, g = 0, b = 0
                    for sy in (y * block)..<((y + 1) * block) {
                        for sx in (x * block)..<((x + 1) * block) { let at = (sy * SceneShots.width + sx) * 4; r += Int(pixels[at]); g += Int(pixels[at + 1]); b += Int(pixels[at + 2]) }
                    }
                    let to = (y * width + x) * 4, area = block * block
                    rgba[to] = UInt8((r + area / 2) / area); rgba[to + 1] = UInt8((g + area / 2) / area); rgba[to + 2] = UInt8((b + area / 2) / area)
                }
            }
        }
        var luma = [Double](repeating: 0, count: count)
        var satArr = [Double](repeating: 0, count: count)
        var sum = 0.0, sum2 = 0.0, minL = 255.0, maxL = 0.0, satSum = 0.0
        var darkCount = 0, brightCount = 0
        for i in 0..<count {
            let o = i * 4
            let r = Double(rgba[o]), g = Double(rgba[o + 1]), b = Double(rgba[o + 2])
            let l = 0.299 * r + 0.587 * g + 0.114 * b
            luma[i] = l
            sum += l; sum2 += l * l
            if l < minL { minL = l }
            if l > maxL { maxL = l }
            if l < 30.0 { darkCount += 1 }
            if l > 210.0 { brightCount += 1 }
            let sat = (max(r, max(g, b)) - min(r, min(g, b))) / 255.0
            satArr[i] = sat
            satSum += sat
        }
        let mean = sum / Double(count)
        let std = max(0.0, sum2 / Double(count) - mean * mean).squareRoot()
        let range = maxL - minL
        // 隅のロゴ・透かしを除いた内側エリアの輪郭密度と中央1:1本編エリアの鮮明度・彩度を集計
        let x0 = max(1, Int(floor(Double(width) * 0.10)))
        let x1 = min(width - 1, Int(ceil(Double(width) * 0.90)))
        let y0 = max(1, Int(floor(Double(height) * 0.15)))
        let y1 = min(height - 1, Int(ceil(Double(height) * 0.88)))
        let cx0 = max(1, Int(floor(Double(width) * 0.18)))
        let cx1 = min(width - 1, Int(ceil(Double(width) * 0.82)))
        let cy0 = max(1, Int(floor(Double(height) * 0.15)))
        let cy1 = min(height - 1, Int(ceil(Double(height) * 0.85)))
        let sq0 = max(1, Int(floor(Double(width) * 0.22)))
        let sq1 = min(width - 1, Int(ceil(Double(width) * 0.78)))
        var innerEdgeSum = 0.0, sharpCount = 0, innerCount = 0
        var cSum = 0.0, cSum2 = 0.0, cEdge = 0.0, cCnt = 0
        var sqSharp = 0, sqSat = 0.0, sqCnt = 0
        for y in y0..<y1 {
            let inCy = y >= cy0 && y < cy1
            for x in x0..<x1 {
                let i = y * width + x
                let g = abs(luma[i + 1] - luma[i - 1]) * 0.5 + abs(luma[i + width] - luma[i - width]) * 0.5
                innerEdgeSum += g
                if g >= 15.0 { sharpCount += 1 }
                innerCount += 1
                if inCy && x >= cx0 && x < cx1 {
                    let l = luma[i]
                    cSum += l; cSum2 += l * l; cEdge += g; cCnt += 1
                }
                if x >= sq0 && x < sq1 {
                    if g >= 15.0 { sqSharp += 1 }
                    sqSat += satArr[i]
                    sqCnt += 1
                }
            }
        }
        let interiorEdge = innerCount > 0 ? innerEdgeSum / Double(innerCount) : 255.0
        let sharpRatio = innerCount > 0 ? Double(sharpCount) / Double(innerCount) : 1.0
        let cMean = cCnt > 0 ? cSum / Double(cCnt) : 128.0
        let centerStd = cCnt > 0 ? max(0.0, cSum2 / Double(cCnt) - cMean * cMean).squareRoot() : 255.0
        let centerEdge = cCnt > 0 ? cEdge / Double(cCnt) : 255.0
        let avgSat = satSum / Double(count)
        let centerSharpRatio = sqCnt > 0 ? Double(sqSharp) / Double(sqCnt) : sharpRatio
        let centerSat = sqCnt > 0 ? sqSat / Double(sqCnt) : avgSat

        // 上下レターボックス（黒帯）の検出
        let bandRows = max(2, Int(floor(Double(height) * 0.14)))
        var topSum = 0.0, topSum2 = 0.0, botSum = 0.0, botSum2 = 0.0
        let bandCnt = Double(bandRows * width)
        for y in 0..<bandRows {
            let tRow = y * width, bRow = (height - 1 - y) * width
            for x in 0..<width {
                let tl = luma[tRow + x], bl = luma[bRow + x]
                topSum += tl; topSum2 += tl * tl
                botSum += bl; botSum2 += bl * bl
            }
        }
        let topMean = topSum / bandCnt, botMean = botSum / bandCnt
        let topStd = max(0.0, topSum2 / bandCnt - topMean * topMean).squareRoot()
        let botStd = max(0.0, botSum2 / bandCnt - botMean * botMean).squareRoot()
        let letterbox = topMean < 16.0 && botMean < 16.0 && topStd < 10.0 && botStd < 10.0

        let darkRatio = Double(darkCount) / Double(count)
        let brightRatio = Double(brightCount) / Double(count)
        let creditLike = avgSat < 0.09 && darkRatio > 0.55 && brightRatio > 0.02 && brightRatio < 0.35

        let poor = (std < 6 && range < 48)
            || (mean < 18 && std < 32)
            || (mean > 238 && std < 32)
            || centerStd < 8.0
            || centerEdge < 2.0
            || (interiorEdge < 5.0 && sharpRatio < 0.03)
            || ((mean > 200 || mean < 50) && interiorEdge < 7.0 && sharpRatio < 0.09)
        if poor { return (true, 0) }
        var edgeSum = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let dx = x + 1 < width ? abs(luma[i + 1] - luma[i]) : 0
                let dy = y + 1 < height ? abs(luma[i + width] - luma[i]) : 0
                edgeSum += (dx + dy) / 510.0
            }
        }
        let bright = mean < 45 ? max(0.2, mean / 45.0) : (mean > 210 ? max(0.2, (255.0 - mean) / 45.0) : 1.0)
        let sharpFactor = min(1.0, max(0.55, sharpRatio / 0.12))
        let centerBonus = min(14.0, centerSharpRatio * 24.0 + centerSat * 18.0)
        let penalty = (letterbox ? 0.78 : 1.0) * (creditLike ? 0.35 : 1.0)
        let score = (((edgeSum / Double(count)) * 140.0 + avgSat * 45.0 + min(std, 65.0) * 0.8) * sharpFactor + centerBonus) * bright * penalty
        if score < 12.0 { return (true, 0) }
        return (false, score)
    }

    // MARK: 表紙（公開されている動画のサムネイル）の取得

    enum CoverDownload: Sendable {
        case image(UIImage)
        case unusable               // 画像がない・形式や大きさが合わない（待っても使えない）
        case failed(refused: Bool)  // 通信の失敗。refused：制限の応答（続けて要求しない）
    }

    /// メインスレッドの外で読み込む。大きすぎるものはファイルサイズで弾いてメモリを圧迫しない。
    nonisolated static func downloadCover(_ raw: String, configuration: URLSessionConfiguration) async -> CoverDownload {
        guard let url = URL(string: raw), isAllowed(url) else { return .unusable }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: configuration, delegate: RefuseOtherHosts(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (fileURL, response) = try? await session.download(for: request), let http = response as? HTTPURLResponse else { return .failed(refused: false) }
        defer { try? FileManager.default.removeItem(at: fileURL) }
        guard http.statusCode == 200 else {
            if [401, 412, 429].contains(http.statusCode) { return .failed(refused: true) }
            return [400, 403, 404, 410].contains(http.statusCode) ? .unusable : .failed(refused: false)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard size > 0, size <= Int64(limit), let data = try? Data(contentsOf: fileURL), let image = UIImage(data: data) else { return .unusable }
        return .image(image)
    }

    nonisolated static func shrink(_ image: UIImage, side: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > side else { return image }
        let scale = side / longest
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// リダイレクト先も、許可したホスト（https）だけ。
    private final class RefuseOtherHosts: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if let url = request.url, ArtworkStore.isAllowed(url) { completionHandler(request) } else { completionHandler(nil) }
        }
    }
}
