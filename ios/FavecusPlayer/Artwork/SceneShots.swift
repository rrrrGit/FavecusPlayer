import Foundation

/// 動画を場面に分け、場面ごとに代表の1コマを選ぶ計算（端末の機能を使わない）。PC版 src/core/media/scene-shots.cjs と同じ計算をする。
/// shared/fixtures/scenes.json で、両方の結果が同じことを確かめる（SceneTests）。計算を変えるときは、両方を直す。
///
/// ・コマは 320×180（RGBA）。動画全体を1秒に framesPerSecond 枚の間隔で、最初から最後まで順に渡す。
///   題名の画面は最後の数秒に出ることが多く、2〜5秒しか続かないため、間引いたり、最初と最後を避けたりしない。
/// ・似たコマが続く間を1つの場面とする。歌詞の字幕が替わっただけで場面が変わらないよう、画面の下のほうの違いは軽くみる。
/// ・代表のコマは、動きが少なく、字幕の少ないもの。題名は少しずつ現れることが多いため、場面が始まって3秒ほどたったコマを優先する。
/// ・同じ絵が何度も出てくるときは、1つにまとめる（出ていた時間は足す）。
struct SceneShots {
    static let width = 320, height = 180, framesPerSecond = 2
    private static let gridW = 24, gridH = 14, gridCells = gridW * gridH * 3
    private static let lyricTop = 0.62, lyricBottom = 0.97, lyricWeight = 0.15 // 歌詞の字幕が出る高さと、そこの違いの重み
    private static let nextCut = 16.0, driftCut = 26.0, sameScene = 7.0        // 前のコマとの違い・場面の最初のコマとの違い・同じ絵とみなす違い（0〜255）
    private static let lyricEdge = 210, pictureEdge = 36, pictureCap = 360, pictureEnough = 0.025, blankPenalty = 30.0
    private static let maxScenes = 260                                         // 手元に残す場面の数（メモリーを使いすぎないため。超えたら、出ていた時間の短いものから捨てる）
    private static let weights: [Double] = (0..<gridH).map { (Double($0) + 0.5) / Double(gridH) < lyricTop ? 1 : lyricWeight }
    private static let weightSum = weights.reduce(0, +) * Double(gridW * 3)

    /// index：add で何番目に渡したコマか。
    struct Shot { var seconds: Double, held: Double, index: Int, frame: [UInt8] }

    private struct Scene { var seconds: Double, held: Double, index: Int, cost: Double, grid: [Double], frame: [UInt8] }
    private struct Current { var from: Double, to: Double, first: [Double], last: [Double], best: Scene? }

    private var scenes: [Scene] = []
    private var current: Current?
    private var previous: [Double]?
    private var count = 0

    /// 続いていないコマ（別の時刻から読み直した部分）を渡す前に呼ぶ。
    mutating func startPart() { close(); previous = nil }

    mutating func add(_ rgba: [UInt8], at seconds: Double) {
        let grid = Self.grid(rgba), move = previous.map { Self.distance(grid, $0) } ?? 50
        previous = grid
        let index = count
        count += 1
        if current.map({ Self.distance(grid, $0.last) > Self.nextCut || Self.distance(grid, $0.first) > Self.driftCut }) ?? true {
            close()
            current = Current(from: seconds, to: seconds, first: grid, last: grid, best: nil)
        }
        current?.last = grid
        current?.to = seconds
        let blank = max(0, 1 - Self.pictureAmount(rgba) / Self.pictureEnough) * Self.blankPenalty
        let cost = min(move, 12) * 0.6 + Self.lyricAmount(rgba) * 160 + blank - min(3, seconds - (current?.from ?? seconds)) * 0.8
        if cost <= current?.best?.cost ?? .infinity { current?.best = Scene(seconds: seconds, held: 0, index: index, cost: cost, grid: grid, frame: rgba) }
    }

    private mutating func close() {
        guard let done = current, var item = done.best else { return }
        current = nil
        item.held = done.to - done.from + 1 / Double(Self.framesPerSecond)
        guard let same = scenes.firstIndex(where: { Self.distance($0.grid, item.grid) < Self.sameScene }) else {
            scenes.append(item)
            if scenes.count > Self.maxScenes, let least = scenes.indices.min(by: { scenes[$0].held < scenes[$1].held }) { scenes.remove(at: least) }
            return
        }
        item.held += scenes[same].held
        if item.cost < scenes[same].cost { scenes[same] = item } else { scenes[same].held = item.held }
    }

    /// 見つけた順の場面。held：出ていた秒数の合計。
    mutating func finish() -> [Shot] {
        close()
        return scenes.map { Shot(seconds: $0.seconds, held: $0.held, index: $0.index, frame: $0.frame) }
    }

    // MARK: 1コマの計算

    /// 24×14に縮めた色。1画素おきに読む。
    private static func grid(_ rgba: [UInt8]) -> [Double] {
        var out = [Double](repeating: 0, count: gridCells)
        rgba.withUnsafeBufferPointer { pixels in
            for y in 0..<gridH {
                let y0 = y * height / gridH, y1 = (y + 1) * height / gridH
                for x in 0..<gridW {
                    let x0 = x * width / gridW, x1 = (x + 1) * width / gridW
                    var r = 0, g = 0, b = 0, count = 0, sy = y0
                    while sy < y1 {
                        var at = (sy * width + x0) * 4
                        let end = (sy * width + x1) * 4
                        while at < end { r += Int(pixels[at]); g += Int(pixels[at + 1]); b += Int(pixels[at + 2]); count += 1; at += 8 }
                        sy += 2
                    }
                    let to = (y * gridW + x) * 3
                    out[to] = Double(r) / Double(count); out[to + 1] = Double(g) / Double(count); out[to + 2] = Double(b) / Double(count)
                }
            }
        }
        return out
    }

    private static func distance(_ a: [Double], _ b: [Double]) -> Double {
        var sum = 0.0
        for y in 0..<gridH {
            var row = 0.0
            for i in (y * gridW * 3)..<((y + 1) * gridW * 3) { row += abs(a[i] - b[i]) }
            sum += row * weights[y]
        }
        return sum / weightSum
    }

    /// 字幕の出る高さにある、強い輪郭の割合。字幕が出ているコマほど大きい。
    static func lyricAmount(_ rgba: [UInt8]) -> Double {
        let y0 = Int(Double(height) * lyricTop), y1 = Int(Double(height) * lyricBottom)
        var edges = 0
        rgba.withUnsafeBufferPointer { pixels in
            for y in y0..<y1 {
                for x in 1..<width {
                    let at = (y * width + x) * 4
                    let r = abs(Int(pixels[at]) - Int(pixels[at - 4])), g = abs(Int(pixels[at + 1]) - Int(pixels[at - 3])), b = abs(Int(pixels[at + 2]) - Int(pixels[at - 2]))
                    if r + g + b > lyricEdge { edges += 1 }
                }
            }
        }
        return Double(edges) / Double((y1 - y0) * width)
    }

    /// 字幕帯より上（左上・右上の透かしを除く、2行おき）の縦横の輪郭の強さ。背景色が同じまま絵や題名がゆっくり現れる動画で、無地の瞬間を避けるために使う。
    private static func pictureAmount(_ rgba: [UInt8]) -> Double {
        let yEnd = Int(Double(height) * lyricTop), topBand = Double(height) * 0.14, leftSkip = Double(width) * 0.36, rightSkip = Double(width) * 0.7
        var sum = 0, count = 0
        rgba.withUnsafeBufferPointer { pixels in
            var y = 2
            while y < yEnd {
                let corner = Double(y) < topBand
                for x in 2..<(width - 2) {
                    if corner, Double(x) < leftSkip || Double(x) > rightSkip { continue }
                    let at = (y * width + x) * 4, up = ((y - 1) * width + x) * 4
                    let r = Int(pixels[at]), g = Int(pixels[at + 1]), b = Int(pixels[at + 2])
                    let across = abs(r - Int(pixels[at - 4])) + abs(g - Int(pixels[at - 3])) + abs(b - Int(pixels[at - 2]))
                    let down = abs(r - Int(pixels[up])) + abs(g - Int(pixels[up + 1])) + abs(b - Int(pixels[up + 2]))
                    let diff = across + down
                    if diff > pictureEdge { sum += min(diff, pictureCap) }
                    count += 1
                }
                y += 2
            }
        }
        return Double(sum) / Double(count * pictureCap)
    }

    private static func luma(_ rgba: [UInt8]) -> [Int] {
        var out = [Int](repeating: 0, count: width * height)
        rgba.withUnsafeBufferPointer { pixels in
            for i in out.indices {
                let r = Int(pixels[i * 4]) * 77, g = Int(pixels[i * 4 + 1]) * 150, b = Int(pixels[i * 4 + 2]) * 29
                out[i] = (r + g + b) >> 8
            }
        }
        return out
    }

    /// 輪郭の強さ（縦と横の明るさの差）を、画面の端の2画素を除いて順に渡す。
    private static func eachEdge(_ luma: [Int], _ body: (_ x: Int, _ y: Int, _ edge: Int) -> Void) {
        luma.withUnsafeBufferPointer { light in
            for y in 2..<(height - 2) {
                for x in 2..<(width - 2) {
                    let i = y * width + x
                    let across = abs(light[i + 1] - light[i - 1]), down = abs(light[i + width] - light[i - width])
                    body(x, y, across + down)
                }
            }
        }
    }

    /// 詳しく調べるときの測定。sharp：歌詞の帯より上の、最も強い輪郭4%の平均（ぼけた画像ほど小さい）。lyric：歌詞の帯にある、強い輪郭の割合。
    static func detail(_ rgba: [UInt8]) -> (sharp: Double, lyric: Double) { detail(luma: luma(rgba)) }

    private static func detail(luma: [Int]) -> (sharp: Double, lyric: Double) {
        var counts = [Int](repeating: 0, count: 511), total = 0, strong = 0, below = 0
        let split = Double(height) * lyricTop
        eachEdge(luma) { _, y, edge in
            if Double(y) < split { counts[edge] += 1; total += 1 } else { below += 1; if edge > 150 { strong += 1 } }
        }
        let wanted = Int(Double(total) * 0.04)
        var left = wanted, sum = 0
        for edge in stride(from: counts.count - 1, to: 0, by: -1) where left > 0 {
            let count = min(left, counts[edge])
            sum += count * edge; left -= count
        }
        return (Double(sum) / Double(wanted), Double(strong) / Double(below))
    }

    /// 落ち着いた背景に題名ロゴだけがある場面で、ロゴへ寄せる切り抜き（16:9）。小さい画像でも読めるようにするため。
    /// 戻り値：[左, 上, 幅, 高さ]（画面に対する割合）。寄せる必要がない・字幕がある・ロゴのほかにも絵があるときは nil。
    static func logoCrop(_ rgba: [UInt8]) -> [Double]? {
        let margin = 1.22, smallest = 0.55, largest = 0.86, mostLyric = 0.02, rest = 0.006
        let luma = Self.luma(rgba), detail = Self.detail(luma: luma)
        guard detail.lyric <= mostLyric else { return nil }
        let w = Double(width), h = Double(height), least = max(40, detail.sharp * 0.33)
        var columns = [Int](repeating: 0, count: width), rows = [Int](repeating: 0, count: height), count = 0
        eachEdge(luma) { x, y, edge in
            // 左上・右上の透かしの文字は数えない
            if Double(y) < h * 0.14, Double(x) < w * 0.36 || Double(x) > w * 0.7 { return }
            if Double(edge) > least { columns[x] += 1; rows[y] += 1; count += 1 }
        }
        guard count > 0 else { return nil }
        // 両端の、ごくわずかな輪郭（飛び散った飾りなど）を除いた範囲
        func span(_ counts: [Int]) -> (Double, Double) {
            let limit = Double(count) * rest
            var low = 0, high = counts.count - 1, sum = 0
            while low < high { sum += counts[low]; if Double(sum) < limit { low += 1 } else { break } }
            sum = 0
            while high > low { sum += counts[high]; if Double(sum) < limit { high -= 1 } else { break } }
            return (Double(low), Double(high))
        }
        let (x0, x1) = span(columns), (y0, y1) = span(rows)
        let size = max((x1 - x0) * margin, (y1 - y0) * margin * w / h, w * smallest) / w
        guard size <= largest else { return nil }
        func place(_ center: Double) -> Double { min(1 - size, max(0, center - size / 2)) }
        func round(_ value: Double) -> Double { floor(value * 1000 + 0.5) / 1000 }
        return [round(place((x0 + x1) / 2 / w)), round(place((y0 + y1) / 2 / h)), round(size), round(size)]
    }
}
