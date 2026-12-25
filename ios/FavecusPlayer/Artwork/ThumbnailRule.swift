import Foundation

/// サムネイルにする画像の選び方（端末の機能を使わない計算だけ）。PC版 src/core/media/thumbnail-rule.cjs と同じ規則。
/// shared/fixtures/cases.json の「Thumbnail〜」の例で、両方の結果が同じことを確かめる（ArtworkTests）。規則を変えるときは、両方を直す。
///
/// 目的：どの作品の、どの動画かが、小さな画像でも分かること。
/// 1) 動画全体を場面に分け（SceneShots）、場面ごとに「題名ロゴ」「会社などのロゴ」「はっきり分かる人物」の点を付ける（SceneNet）。
/// 2) 点の高い場面だけを詳しく調べ（鮮明さ・歌詞の字幕・アニメの顔）、点を直す。
///    題名ロゴか人物のどちらかがはっきり分かれば合格。両方が写っている場面は、さらに高くする。
/// 3) 公開されている動画のサムネイルも、同じ基準で点を付ける。合格していれば、場面のほうが明らかによいときを除いて、そのまま使う。
/// 4) 合格がなければ、実写の人物の顔を探す。それもなければ、点の高いもの・見栄えのよいものを使う。
enum ThumbnailRule {
    /// 規則の版。上げると、保存済みの画像を裏で1回ずつ選び直す。
    static let version = 3
    static let clear = 0.5                       // この点以上なら、題名か人物がはっきり分かる（合格）
    private static let weak = 0.25               // 合格がないときに、この点以上なら、見栄えの点数より優先する
    private static let coverMargin = 0.25        // 公開されているサムネイルに足す点（投稿した人が選んだ画像で、画質がよく、字幕もないことが多い）
    private static let titleCandidates = 6, personCandidates = 14 // 詳しく調べる場面の数
    static let realFaceScenes = 24               // 実写の顔を探す場面の上限
    private static let realFaceRatio = 0.1, realFaceMin = 2       // 調べた場面のうち、この割合以上（かつこの数以上）で見つかったときだけ信用する
    private static let printSide = 16
    private static let samePrintLevel = 0.93

    /// その画像で分かるもの。real：実写の人物の顔。
    enum Found: String, Codable, Sendable { case title, person, real }

    /// 1つの場面を手早く見た結果。title・brand・person：0〜1。held：出ていた秒数。lyric：字幕の量。
    struct Glance: Equatable, Sendable {
        var title = 0.0, brand = 0.0, person = 0.0, held = 0.0, lyric = 0.0
    }

    /// 場面の点。total は 0〜約1.4。
    struct Score: Equatable, Sendable { var title = 0.0, person = 0.0, total = 0.0 }

    /// 1枚の画像（表紙・場面）を調べた結果。詳しく調べていない場面は、点が 0。
    struct Look: Equatable, Sendable {
        var score = Score()
        var flat = false        // 暗転・白飛び・単色
        var quality = 0.0       // 見栄えの点数
        var real: Double?       // 実写の顔の点数（調べていなければ nil）
        var same = false        // 表紙と同じ絵（場面だけ）
        var official = false    // 公開されているサムネイル（表紙だけ）
    }

    enum Use: Equatable, Sendable { case cover, scene(Int), none }
    struct Pick: Equatable, Sendable {
        var use: Use
        var found: Found?
    }

    private static func clamp(_ value: Double, _ low: Double = 0, _ high: Double = 1) -> Double { min(high, max(low, value)) }

    /// 詳しく調べる場面の番号。
    static func shortlist(_ scenes: [Glance]) -> [Int] {
        func best(_ count: Int, _ value: (Glance) -> Double) -> [Int] {
            scenes.enumerated().map { (index: $0.offset, value: value($0.element)) }
                .sorted { $0.value != $1.value ? $0.value > $1.value : $0.index < $1.index }
                .prefix(count).map(\.index)
        }
        let title = best(titleCandidates) { $0.title * (1 - 0.8 * $0.brand) * min(1, 0.5 + $0.held / 4) }
        let person = best(personCandidates) { $0.person - $0.lyric * 1.5 + min($0.held, 3) * 0.02 }
        return Set(title + person).sorted()
    }

    /// 1つの場面の点。sharp：鮮明さ、lyric：字幕の量（どちらも SceneShots.detail）、face：アニメの顔の点数（AnimeFaceDetector.faceBonus）。
    static func score(title: Double, brand: Double, person: Double, held: Double, sharp: Double, lyric: Double, face: Double) -> Score {
        let steady = clamp(held / 2, 0.5), covered = 1 - 0.18 * clamp(lyric / 0.1), clear = clamp((sharp - 60) / 90)
        // 1つの長い式にすると、コンパイルが終わらないことがある
        let logoBase = clamp(title * (1 - 0.8 * brand)), logoHeld = 0.8 + 0.2 * steady, logoClear = 0.75 + 0.25 * clear
        let personFace = 0.45 + 0.55 * clamp((face - 30) / 32), personClear = 0.7 + 0.3 * clear, personHeld = 0.9 + 0.1 * steady
        let logo = logoBase * logoHeld * logoClear * covered, people = person * personFace * personClear * personHeld * covered
        // 題名の弱い点（0.7未満）は、模様や風景の取り違えが多いので割り引く。人物の弱い点は、それより当てになる
        let sure = logo * clamp((logo - 0.3) / 0.4)
        return Score(title: sure, person: people, total: max(sure, people * 0.92) + 0.45 * min(logo, people))
    }

    /// 音声だけを保存した曲で、部分的に取得して調べる時刻（秒）。題名ロゴの出やすい、最初の約45秒と最後の数秒を中心にする。
    static func probeTimes(duration: Double) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [2, 12, 17, 22, 32, 42, 72] }
        let wanted: [Double] = [2, 12, 17, 22, 32, 42, 72, duration * 0.45, duration - 37, duration - 7]
        var times: [Double] = []
        for at in wanted {
            let time = floor(clamp(at, 0, max(0, duration - 1)) * 10 + 0.5) / 10
            if times.allSatisfy({ abs($0 - time) >= 4 }) { times.append(time) }
        }
        return times.sorted()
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

    /// cover：表紙（画像がなければ nil）。scenes：見つけた順の場面。
    static func pick(cover: Look?, scenes: [Look] = []) -> Pick {
        func best(_ accept: (Look) -> Bool, _ value: (Look) -> Double) -> Int? {
            var chosen: Int?, top = -Double.infinity
            for (index, scene) in scenes.enumerated() where accept(scene) && value(scene) > top { chosen = index; top = value(scene) }
            return chosen
        }
        func kind(_ score: Score) -> Found { score.title >= score.person ? .title : .person }
        let top = best({ $0.score.total > 0 }, { $0.score.total }), value = top.map { scenes[$0].score.total } ?? 0
        let coverValue = cover.map { $0.score.total + ($0.official ? coverMargin : 0) } ?? 0
        if let cover, cover.score.total >= clear, coverValue >= value { return Pick(use: .cover, found: kind(cover.score)) }
        if let top, value >= clear {
            let scene = scenes[top], keepsCover = cover.map { !$0.flat } == true && scene.same
            return Pick(use: keepsCover ? .cover : .scene(top), found: kind(scene.score))
        }
        if let cover, !cover.flat, (cover.real ?? 0) > 0 { return Pick(use: .cover, found: .real) }
        let checked = scenes.compactMap(\.real), found = checked.filter { $0 > 0 }.count
        if found >= max(realFaceMin, Int((Double(checked.count) * realFaceRatio).rounded(.up))),
           let index = best({ ($0.real ?? 0) > 0 && !$0.flat }, { ($0.real ?? 0) + $0.quality }) { return Pick(use: .scene(index), found: .real) }
        let usable = cover.map { !$0.flat || $0.score.total >= weak } ?? false
        if let top, value >= weak, !(usable && coverValue >= value) { return Pick(use: .scene(top), found: nil) }
        if usable { return Pick(use: .cover, found: nil) }
        if let index = best({ !$0.flat }, { $0.quality }) { return Pick(use: .scene(index), found: nil) }
        return Pick(use: cover == nil ? .none : .cover, found: nil)
    }

    /// 題名ロゴだけの場面か（人物も写っていれば、切り抜かずに両方を見せる）。
    static func isLogoOnly(_ score: Score) -> Bool { score.title >= clear && score.person < 0.3 }

    // MARK: 画素の計算（RGBA）

    /// 絵を見比べるための16×16の明るさ。aspect（幅÷高さ）を渡すと、その比率になるよう中央を切り抜いてから縮める（公開されているサムネイルは、動画の上下を切り落としたものが多い）。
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
}
