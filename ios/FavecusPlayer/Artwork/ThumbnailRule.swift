import Foundation

/// サムネイルにする画像の選び方（端末の機能を使わない計算だけ）。PC版 src/core/media/thumbnail-rule.cjs と同じ規則。
/// shared/fixtures/cases.json の「thumbnail:」の例で、両方の結果が同じことを確かめる（ArtworkTests）。規則を変えるときは、両方を直す。
///
/// 1) 今の画像（表紙）に、はっきりした顔があれば、そのまま使う。1本だけの動画の表紙は、公開されている動画のサムネイル。
/// 2) なければ動画の中を調べ、はっきりした顔のある場面のうち、最も見栄えのよい場面を使う。
/// 3) どちらにも顔がなければ、今の画像を使う。画像がない・不良（暗転・白飛び・単色など）のときだけ、最も見栄えのよい場面を使う。
enum ThumbnailRule {
    /// 規則の版。上げると、保存済みの画像を裏で1回ずつ選び直す。
    static let version = 2
    /// 1本の動画で調べる場面の上限。音声だけの保存では、配信から audioScenes 場面だけを部分取得する。
    static let sceneLimit = 40
    static let audioScenes = 8
    private static let clearNeighbors = 6      // アニメ・イラストの顔：検出の一致数。5以下は、文字や模様への誤検出が混ざる
    private static let clearFaceBonus = 42.0   // アニメ・イラストの顔：大きさ・位置・鮮明さの点数（faceBonus）
    static let coverAngles: [Double] = [-20, 20, -40, 40] // 表紙を調べる傾き（度）。1枚だけなので、傾いた顔も探す
    private static let coverFaceWidth = 0.05   // 表紙の顔の大きさの下限（幅に対する割合）
    private static let realFaceRatio = 0.1     // 実写の顔：調べた場面のうち、この割合以上（かつ realFaceScenes 以上）で見つかったときだけ信用する
    private static let realFaceScenes = 2
    private static let printSide = 16
    private static let samePrintLevel = 0.93

    enum FaceKind: String, Codable, Sendable { case anime, real }

    /// 1枚の画像を調べた結果。clear：アニメ・イラストの顔がはっきりしている。realBonus：実写の顔の点数。same：表紙と同じ絵。
    struct Look: Equatable, Sendable {
        var flat = false
        var score = 0.0
        var faceBonus = 0.0
        var clear = false
        var realBonus = 0.0
        var same = false
    }

    enum Use: Equatable, Sendable { case cover, scene(Int), none }
    struct Pick: Equatable, Sendable {
        var use: Use
        var face: FaceKind?
    }

    /// 調べる時刻（秒）。最初と最後の題字・暗転を避け、間を等分する。長さが不明なら、決まった間隔。
    static func sceneTimes(duration: Double, limit: Int = sceneLimit) -> [Double] {
        let count = max(1, limit)
        guard duration.isFinite, duration > 0 else { return (0..<count).map { Double(5 + $0 * 5) } }
        if duration < 2 { return [0] }
        let from = duration * 0.04, step = duration * 0.92 / Double(count)
        var times: [Double] = []
        for index in 0..<count {
            let at = floor((from + step * (Double(index) + 0.5)) * 10 + 0.5) / 10
            if times.last.map({ at - $0 >= 0.5 }) ?? true { times.append(at) }
        }
        return times
    }

    /// アニメ・イラストの顔が、はっきりしているか。
    static func clearFace(_ faces: [AnimeFaceDetector.Face]) -> Bool {
        faces.contains { $0.neighbors >= clearNeighbors && AnimeFaceDetector.faceBonus(for: [$0]) >= clearFaceBonus }
    }

    /// 表紙に顔があるか。faces：ある傾きで見つかった顔（一致数と、幅に対する割合）。ratio：傾けた画像の幅÷元の幅。
    /// 表紙は、動画を代表する画像として選ばれているため、確かに検出できていれば、位置や大きさの点数は問わない。
    static func coverFace(_ faces: [(neighbors: Int, width: Double)], ratio: Double = 1) -> Bool {
        faces.contains { $0.neighbors >= clearNeighbors && $0.width * ratio >= coverFaceWidth }
    }

    /// 実写の顔の点数。width・centerX は、画像の幅に対する割合。小さすぎる顔は 0。
    static func realFaceBonus(width: Double, centerX: Double) -> Double {
        guard width >= 0.05 else { return 0 }
        let size = width <= 0.34 ? min(16, max(0, (width - 0.04) * 54)) : max(8, 16 - (width - 0.34) * 70)
        let dx = abs(centerX - 0.5)
        return (34 + size) * (dx <= 0.24 ? 1.10 : (dx <= 0.32 ? 1.0 : 0.70))
    }

    /// 同じ絵かどうか。a・b は、16×16に縮めた明るさ（0〜255）。明るさの違い・歌詞の字幕程度の違いは、同じ絵とみなす。
    static func samePrint(_ a: [Double], _ b: [Double]) -> Bool {
        let count = printSide * printSide
        guard a.count == count, b.count == count else { return false }
        let meanA = a.reduce(0, +) / Double(count), meanB = b.reduce(0, +) / Double(count)
        var ab = 0.0, aa = 0.0, bb = 0.0
        for index in 0..<count {
            let x = a[index] - meanA, y = b[index] - meanB
            ab += x * y; aa += x * x; bb += y * y
        }
        return aa > Double(count) && bb > Double(count) && ab / (aa * bb).squareRoot() >= samePrintLevel
    }

    /// cover：表紙（画像がなければ nil）。scenes：調べた順の場面。
    static func pick(cover: Look?, scenes: [Look] = []) -> Pick {
        let usesCover = cover.map { !$0.flat } ?? false
        if let cover, usesCover {
            if cover.clear { return Pick(use: .cover, face: .anime) }
            if cover.realBonus > 0 { return Pick(use: .cover, face: .real) }
        }
        let usable = scenes.enumerated().filter { !$0.element.flat }
        func best(_ accept: (Look) -> Bool, _ value: (Look) -> Double) -> Int? {
            var chosen: Int?, top = -Double.infinity
            for (index, scene) in usable where accept(scene) && value(scene) > top { chosen = index; top = value(scene) }
            return chosen
        }
        if usesCover, usable.contains(where: { $0.element.same && $0.element.clear }) { return Pick(use: .cover, face: .anime) }
        if let index = best({ $0.clear }, { $0.score + $0.faceBonus }) { return Pick(use: .scene(index), face: .anime) }
        let found = usable.filter { $0.element.realBonus > 0 }.count
        if found >= max(realFaceScenes, Int((Double(usable.count) * realFaceRatio).rounded(.up))) {
            if usesCover, usable.contains(where: { $0.element.same && $0.element.realBonus > 0 }) { return Pick(use: .cover, face: .real) }
            if let index = best({ $0.realBonus > 0 }, { $0.score + $0.realBonus }) { return Pick(use: .scene(index), face: .real) }
        }
        if usesCover { return Pick(use: .cover, face: nil) }
        if let index = best({ _ in true }, { $0.score + $0.faceBonus }) { return Pick(use: .scene(index), face: nil) }
        return Pick(use: cover == nil ? .none : .cover, face: nil)
    }

    // MARK: 画素の計算（RGBA）

    /// 絵を見比べるための16×16の明るさ。aspect（幅÷高さ）を渡すと、その比率になるよう中央を切り抜いてから縮める（表紙は、動画の上下を切り落としたものが多い）。
    static func picturePrint(rgba: [UInt8], width: Int, height: Int, aspect: Double? = nil) -> [Double] {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return [] }
        let ratio = aspect ?? Double(width) / Double(height)
        guard ratio.isFinite, ratio > 0 else { return [] }
        let w = max(1, min(width, Int((Double(height) * ratio).rounded()))), h = max(1, min(height, Int((Double(width) / ratio).rounded())))
        let left = (width - w) / 2, top = (height - h) / 2
        var out = [Double](repeating: 0, count: printSide * printSide)
        for y in 0..<printSide {
            let y0 = top + y * h / printSide, y1 = max(y0 + 1, top + (y + 1) * h / printSide)
            for x in 0..<printSide {
                let x0 = left + x * w / printSide, x1 = max(x0 + 1, left + (x + 1) * w / printSide)
                var sum = 0.0
                for sy in y0..<y1 {
                    for sx in x0..<x1 {
                        let o = (sy * width + sx) * 4
                        sum += Double(rgba[o]) * 0.299 + Double(rgba[o + 1]) * 0.587 + Double(rgba[o + 2]) * 0.114
                    }
                }
                out[y * printSide + x] = sum / Double((y1 - y0) * (x1 - x0))
            }
        }
        return out
    }

    /// 画像を中心のまわりに傾ける。外側は灰色で埋める。
    static func rotated(rgba: [UInt8], width: Int, height: Int, degrees: Double) -> (rgba: [UInt8], width: Int, height: Int) {
        let angle = degrees * .pi / 180, cosine = cos(angle), sine = sin(angle)
        let dw = Double(width), dh = Double(height)
        let w = Int((abs(dw * cosine) + abs(dh * sine) - 1e-6).rounded(.up)), h = Int((abs(dw * sine) + abs(dh * cosine) - 1e-6).rounded(.up))
        var out = [UInt8](repeating: 128, count: w * h * 4)
        for y in 0..<h {
            let dy = Double(y) + 0.5 - Double(h) / 2
            for x in 0..<w {
                let dx = Double(x) + 0.5 - Double(w) / 2, o = (y * w + x) * 4
                let sx = Int((dx * cosine + dy * sine + dw / 2).rounded(.down)), sy = Int((dy * cosine - dx * sine + dh / 2).rounded(.down))
                if sx >= 0, sy >= 0, sx < width, sy < height {
                    let from = (sy * width + sx) * 4
                    out[o] = rgba[from]; out[o + 1] = rgba[from + 1]; out[o + 2] = rgba[from + 2]
                }
                out[o + 3] = 255
            }
        }
        return (out, w, h)
    }
}
