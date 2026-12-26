import AVFoundation
import SwiftUI
import UIKit

/// アラームの音に選べる曲（保存済みで、端末で再生できるもの）。
struct AlarmSong: Identifiable, Equatable {
    var key: String
    var title: String
    var file: URL
    var id: String { key }
}

@MainActor
struct AlarmSongCatalog {
    let store: LibraryStore
    let downloads: DownloadService?
    let artwork: ArtworkStore?

    init(store: LibraryStore, downloads: DownloadService?, artwork: ArtworkStore? = nil) {
        self.store = store
        self.downloads = downloads
        self.artwork = artwork
    }

    /// ライブラリの全曲のうち、保存済み（Bilibiliは音声または動画、ローカルはファイル）のもの。同じ曲は1つにまとめる。
    func songs() -> [AlarmSong] {
        var seen = Set<String>(), result: [AlarmSong] = []
        for playlist in store.document?.playlists ?? [] {
            for entry in playlist.entries {
                guard let song = song(for: entry), seen.insert(song.key).inserted else { continue }
                result.append(song)
            }
        }
        return result
    }

    func file(forKey key: String) -> URL? {
        if key.hasPrefix("local:") {
            let name = String(key.dropFirst(6))
            guard store.mediaFiles.contains(name) else { return nil }
            return store.mediaDirectory.appendingPathComponent(name)
        }
        return downloads?.savedFile(key: key) ?? downloads?.savedFile(key: key, kind: "video")
    }

    /// 曲のサムネイル画像（範囲選択画面のジャケット・背景用）。
    func cover(forKey key: String) -> UIImage? { artwork?.image(for: key) }

    /// メディアキーの曲の曲名（鳴動画面のタイトル表示用。空なら nil）。
    func title(forKey key: String) -> String? {
        for playlist in store.document?.playlists ?? [] {
            for entry in playlist.entries {
                let matches: Bool
                if entry.type == "bilibili" { matches = downloads?.entryKeys[entry.id] == key }
                else { matches = entry.fileName.map { "local:" + $0 } == key }
                if matches {
                    let trimmed = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : trimmed
                }
            }
        }
        return nil
    }

    /// ライブラリ全曲のメディアキー → 曲名（一覧の表示用。保存済みでなくても名前が引ける）。
    func titlesByKey() -> [String: String] {
        var result: [String: String] = [:]
        for playlist in store.document?.playlists ?? [] {
            for entry in playlist.entries {
                let key: String?
                if entry.type == "bilibili" { key = downloads?.entryKeys[entry.id] }
                else { key = entry.fileName.map { "local:" + $0 } }
                if let key, result[key] == nil { result[key] = entry.title.isEmpty ? "（無題）" : entry.title }
            }
        }
        return result
    }

    /// メディアキーの曲の、登録曲ID（再生に使う）。保存の有無は問わない。
    func entryId(forKey key: String) -> String? {
        for playlist in store.document?.playlists ?? [] {
            for entry in playlist.entries {
                if entry.type == "bilibili" { if downloads?.entryKeys[entry.id] == key { return entry.id } }
                else if let name = entry.fileName, "local:" + name == key { return entry.id }
            }
        }
        return nil
    }

    fileprivate func song(for entry: EntryItem) -> AlarmSong? {
        if entry.type == "bilibili" {
            guard let downloads, let key = downloads.entryKeys[entry.id], let file = downloads.savedFile(key: key) ?? downloads.savedFile(key: key, kind: "video") else { return nil }
            return AlarmSong(key: key, title: entry.title, file: file)
        }
        guard let name = entry.fileName, store.mediaFiles.contains(name) else { return nil }
        return AlarmSong(key: "local:" + name, title: entry.title, file: store.mediaDirectory.appendingPathComponent(name))
    }

    /// 全曲の保存有無をディレクトリ1回の走査でまとめて調べ、UIスレッドの連続I/Oを避ける。
    func songsByEntryId() async -> [String: AlarmSong] {
        let playlists = store.document?.playlists ?? []
        let mediaDirectory = store.mediaDirectory
        let mediaFiles = store.mediaFiles
        let downloadsDirectory = downloads?.directory
        let entryKeys = downloads?.entryKeys ?? [:]
        var audioNames: [String: String] = [:]
        var videoNames: [String: String] = [:]
        if let downloads {
            for record in downloads.records.values where record.state == .completed {
                guard let name = record.fileName else { continue }
                if record.kind == "audio" { audioNames[record.key] = name }
                else if record.kind == "video" { videoNames[record.key] = name }
            }
        }
        let audioMap = audioNames
        let videoMap = videoNames
        return await Task.detached(priority: .userInitiated) {
            let existingDownloads: Set<String>
            if let downloadsDirectory {
                existingDownloads = Set((try? FileManager.default.contentsOfDirectory(atPath: downloadsDirectory.path)) ?? [])
            } else {
                existingDownloads = []
            }
            var songs: [String: AlarmSong] = [:]
            for list in playlists {
                for entry in list.entries {
                    if entry.type == "bilibili" {
                        guard let downloadsDirectory, let key = entryKeys[entry.id] else { continue }
                        let pickedName: String?
                        if let name = audioMap[key], existingDownloads.contains(name) { pickedName = name }
                        else if let name = videoMap[key], existingDownloads.contains(name) { pickedName = name }
                        else { pickedName = nil }
                        if let pickedName {
                            songs[entry.id] = AlarmSong(key: key, title: entry.title, file: downloadsDirectory.appendingPathComponent(pickedName))
                        }
                    } else if let name = entry.fileName, mediaFiles.contains(name) {
                        songs[entry.id] = AlarmSong(key: "local:" + name, title: entry.title, file: mediaDirectory.appendingPathComponent(name))
                    }
                }
            }
            return songs
        }.value
    }
}

/// 音を選ぶ。曲を選んだときは、続けて鳴らす部分を決める。
struct AlarmSoundPicker: View {
    /// 選べる曲と、入っているリスト。同じ曲は1つにまとめる。
    private struct Choice: Identifiable {
        let song: AlarmSong
        let listName: String
        var search: String
        var id: String { song.key }
    }

    let catalog: AlarmSongCatalog
    let current: AlarmSound?
    /// 保存した曲から、抽選で選ぶ。
    var randomSelected = false
    let onPick: @MainActor (AlarmSound?) -> Void
    let onRandom: @MainActor () -> Void
    @State private var query = ""
    @State private var choices: [Choice]?
    @State private var limit = 50
    @State private var showsHelp = false

    private var found: [Choice] {
        let words = PlaylistEntryFilter.normalize(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return choices ?? [] }
        return (choices ?? []).filter { choice in words.allSatisfy { choice.search.contains($0) } }
    }

    var body: some View {
        let found = self.found
        SettingsPage("音") {
            RowGroup {
                Button { onPick(nil) } label: { fixedRow("最初から入っている音", on: current == nil && !randomSelected) }.buttonStyle(.plain)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 0) {
                        Button(action: onRandom) { fixedRow("保存した曲からランダム", on: randomSelected) }.buttonStyle(.plain)
                        HelpMark(title: "保存した曲からランダム", open: $showsHelp).padding(.leading, 12)
                    }
                    if showsHelp { HelpText(text: "曲の最初の30秒を鳴らします。お気に入りの曲は、少し選ばれやすくなります。") }
                }
            }
            RowGroup("保存した曲") {
                SearchField(prompt: "曲名・リスト名で検索", text: $query)
                if choices == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 20)
                } else if found.isEmpty {
                    Note(query.isEmpty ? "保存した曲はありません。" : "見つかりませんでした。")
                }
                LazyVStack(spacing: 0) {
                    ForEach(found.prefix(limit)) { choice in
                        NavigationLink {
                            AlarmRangeEditor(song: choice.song, initial: current?.mediaKey == choice.id ? current : nil, catalog: catalog) { onPick($0) }
                        } label: {
                            songRow(choice)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if found.count > limit { Button("さらに表示") { limit += 50 }.buttonStyle(SmallButtonStyle(fills: true)) }
            }
        }
        .onChange(of: query) { _ in limit = 50 }
        .task { choices = await load() }
    }

    private func fixedRow(_ title: String, on: Bool) -> some View {
        ValueRow(title) {
            if on { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.accent) }
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func songRow(_ choice: Choice) -> some View {
        HStack(spacing: 10) {
            if let artwork = catalog.artwork { SongArtworkTile(loader: artwork.rows, key: choice.id, side: 78, corner: 7) }
            VStack(alignment: .leading, spacing: 4) {
                Text(choice.song.title.isEmpty ? "（無題）" : choice.song.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.text)
                Text(choice.listName).font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: current?.mediaKey == choice.id ? "checkmark" : "chevron.right").font(.system(size: 13, weight: .semibold))
                .foregroundStyle(current?.mediaKey == choice.id ? Theme.accent : Theme.faint)
        }
        .frame(minHeight: 64)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) { Theme.rowLine.frame(height: 1) }
    }

    private func load() async -> [Choice] {
        let songs = await catalog.songsByEntryId()
        var positions: [String: Int] = [:], result: [Choice] = []
        for list in catalog.store.document?.playlists ?? [] {
            for entry in list.entries {
                guard let song = songs[entry.id] else { continue }
                if let position = positions[song.key] {
                    result[position].search += " " + PlaylistEntryFilter.normalize(list.name)
                } else {
                    positions[song.key] = result.count
                    result.append(Choice(song: song, listName: list.name, search: PlaylistEntryFilter.normalize("\(song.title) \(entry.videoId ?? "") \(list.name)")))
                }
            }
        }
        return result
    }
}

/// 波形スクロール＋左右ハンドル伸縮＋全体ミニマップによるアラーム範囲選択。
struct AlarmRangeEditor: View {
    let song: AlarmSong
    let initial: AlarmSound?
    let artwork: UIImage?
    let catalog: AlarmSongCatalog?
    let onDone: (AlarmSound) -> Void

    @State private var loadedArtwork: UIImage?
    @State private var range = AlarmRangeState(totalDuration: 0, startSeconds: 0, durationSeconds: AlarmSound.maxDuration)
    @State private var waveform: [Float] = []
    @State private var failed = false

    @State private var player: AVAudioPlayer?
    @State private var fallbackPlayer: AVPlayer?
    @State private var isPlaying = false
    @State private var playheadSeconds: Double = 0
    @State private var playbackTask: Task<Void, Never>?

    @State private var dragOrigin: AlarmRangeState?
    @State private var draggingSide: DragSide?
    @State private var resumeAfterDrag = false
    @State private var lastHapticSecond: Int?
    @State private var hapticGenerator: UISelectionFeedbackGenerator?

    private enum DragSide { case scroll, left, right }

    private var displayArtwork: UIImage? { artwork ?? loadedArtwork }

    init(
        song: AlarmSong,
        initial: AlarmSound?,
        artwork: UIImage? = nil,
        catalog: AlarmSongCatalog? = nil,
        onDone: @escaping (AlarmSound) -> Void
    ) {
        self.song = song
        self.initial = initial
        self.artwork = artwork
        self.catalog = catalog
        self.onDone = onDone
    }

    var body: some View {
        GeometryReader { outer in
            let compact = outer.size.height < 680
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    trackHeader(artworkSize: compact ? 112 : 156)
                        .padding(.top, compact ? 6 : 10)
                        .padding(.horizontal, 24)

                    if failed {
                        Note("この曲を読み込めませんでした。", warning: true).padding(24)
                    } else if range.totalDuration > 0 {
                        minimapSection
                            .padding(.horizontal, 20)
                            .padding(.top, compact ? 10 : 14)
                        waveformSection
                            .padding(.horizontal, 16)
                            .padding(.top, compact ? 8 : 10)
                        timeRow
                            .padding(.horizontal, 20)
                            .padding(.top, 6)
                        playbackControls
                            .padding(.top, compact ? 10 : 16)
                            .padding(.bottom, 16)
                    } else {
                        ProgressView("曲を読み込んでいます…")
                            .tint(Theme.mint)
                            .foregroundStyle(Theme.muted)
                            .padding(.vertical, 48)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            AlarmRangeBackdrop(artwork: displayArtwork).equatable()
        }
        .navigationTitle("鳴らす部分")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("決定") {
                    stopPreview()
                    onDone(AlarmSound(mediaKey: song.key, startSeconds: range.startSeconds, durationSeconds: range.durationSeconds).normalized())
                }
                .disabled(range.totalDuration <= 0)
            }
        }
        .tint(Theme.accent)
        .task { await load() }
        .onDisappear { stopPreview() }
    }

    // MARK: - ジャケット

    private func trackHeader(artworkSize: CGFloat) -> some View {
        VStack(spacing: artworkSize < 130 ? 8 : 12) {
            Text(song.title)
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            ZStack {
                Theme.panel
                if let displayArtwork {
                    FilledCoverImage(image: displayArtwork)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 46, weight: .medium))
                        .foregroundStyle(Theme.accent.opacity(0.85))
                }
            }
            .frame(width: artworkSize, height: artworkSize)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.5), radius: 18, y: 10)
        }
    }

    // MARK: - 曲全体ミニマップ

    private var minimapSection: some View {
        VStack(spacing: 5) {
            HStack {
                Text("曲全体")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                Spacer()
                Text(Self.clock(range.totalDuration))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.muted)
            }
            GeometryReader { geo in
                let w = max(1.0, Double(geo.size.width))
                let h = Double(geo.size.height)
                let leftX = (range.startSeconds / range.totalDuration) * w
                let selW = max(6.0, (range.durationSeconds / range.totalDuration) * w)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.07))

                    Canvas { ctx, size in
                        let bars = max(1, Int(size.width / 3))
                        for i in 0..<bars {
                            let ratio = Double(i) / Double(bars)
                            let amp = sampleAmplitude(atRatio: ratio)
                            let bh = max(2, CGFloat(amp) * (size.height - 4))
                            let rect = CGRect(x: CGFloat(i) * 3, y: size.height - bh, width: 2, height: bh)
                            ctx.fill(Path(rect), with: .color(Theme.text.opacity(0.32)))
                        }
                    }

                    Rectangle()
                        .fill(Theme.accent.opacity(0.28))
                        .frame(width: CGFloat(max(0, min(w - leftX, selW))), height: CGFloat(h))
                        .overlay(alignment: .leading) { Rectangle().fill(Theme.mint).frame(width: 2) }
                        .overlay(alignment: .trailing) { Rectangle().fill(Theme.mint).frame(width: 2) }
                        .offset(x: CGFloat(max(0, min(w - 6, leftX))))
                }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if dragOrigin == nil {
                                dragOrigin = range
                                resumeAfterDrag = isPlaying
                            }
                            let ratio = Double(value.location.x) / w
                            let updated = range.jumpingToMinimap(ratio: ratio)
                            applyInteractiveRange(updated)
                        }
                        .onEnded { _ in
                            finishInteractiveDrag()
                        }
                )
            }
            .frame(height: 24)
        }
    }

    // MARK: - 拡大波形＋左右ハンドル

    private var waveformSection: some View {
        GeometryReader { geo in
            let w = max(1, Double(geo.size.width))
            let h = Double(geo.size.height)
            let baselineY = h - 18
            let leftX = range.x(for: range.startSeconds, viewportWidth: w)
            let rightX = range.x(for: range.endSeconds, viewportWidth: w)
            let clampedLeft = max(0, min(w, leftX))
            let clampedRight = max(clampedLeft, min(w, rightX))

            ZStack(alignment: .topLeading) {
                // 波形バー本体
                Canvas { ctx, size in
                    let canvasW = Double(size.width)
                    let maxBarH = max(10.0, baselineY - 16.0)
                    let stepPx: Double = 5.5
                    let barW: Double = 2.6
                    var x: Double = 2
                    while x < canvasW - 2 {
                        let sec = range.seconds(forX: x, viewportWidth: w)
                        if sec >= 0 && sec <= range.totalDuration {
                            let ratio = sec / range.totalDuration
                            let amp = sampleAmplitude(atRatio: ratio)
                            let bh = max(4.0, Double(amp) * maxBarH)
                            let inside = sec >= range.startSeconds && sec <= range.endSeconds
                            let played = isPlaying && inside && sec <= playheadSeconds
                            let color: Color = played ? Theme.mint : (inside ? .white : Theme.text.opacity(0.28))
                            let rect = CGRect(x: x - barW / 2, y: baselineY - bh, width: barW, height: bh)
                            ctx.fill(Path(roundedRect: rect, cornerRadius: 1.3), with: .color(color))
                        }
                        x += stepPx
                    }
                }

                // 選択枠の半透明ハイライト
                Rectangle()
                    .fill(Color.white.opacity(0.09))
                    .overlay(alignment: .top) { Rectangle().fill(Color.white.opacity(0.24)).frame(height: 1) }
                    .frame(width: CGFloat(max(0, clampedRight - clampedLeft)), height: CGFloat(max(0, baselineY - 10)))
                    .offset(x: CGFloat(clampedLeft), y: 10)
                    .allowsHitTesting(false)

                // 再生位置ライン
                if isPlaying {
                    let px = range.x(for: playheadSeconds, viewportWidth: w)
                    if px >= 0 && px <= w {
                        Rectangle()
                            .fill(Color.white)
                            .shadow(color: .white.opacity(0.85), radius: 4)
                            .frame(width: 2, height: CGFloat(max(0, baselineY - 10)))
                            .offset(x: CGFloat(px - 1), y: 10)
                            .allowsHitTesting(false)
                    }
                }

                // ベースライン
                Rectangle()
                    .fill(Color.white.opacity(0.75))
                    .frame(height: 2)
                    .offset(y: CGFloat(baselineY))
                    .allowsHitTesting(false)

                // 左ハンドル（開始位置：1秒幅まで縮めても摘みやすいようヒット領域を左寄せ）
                if leftX >= -24 && leftX <= w + 24 {
                    rangeHandle(isDragging: draggingSide == .left, height: CGFloat(h), alignmentOffset: 6)
                        .offset(x: CGFloat(leftX - 24))
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("waveformArea"))
                                .onChanged { value in
                                    if dragOrigin == nil {
                                        dragOrigin = range
                                        draggingSide = .left
                                        resumeAfterDrag = isPlaying
                                    }
                                    guard let origin = dragOrigin else { return }
                                    applyInteractiveRange(origin.draggingLeft(byPixelDelta: Double(value.translation.width), viewportWidth: w))
                                }
                                .onEnded { _ in finishInteractiveDrag() }
                        )
                        .accessibilityLabel("鳴らし始める位置")
                }

                // 右ハンドル（終了位置：ヒット領域を右寄せ）
                if rightX >= -24 && rightX <= w + 24 {
                    rangeHandle(isDragging: draggingSide == .right, height: CGFloat(h), alignmentOffset: -6)
                        .offset(x: CGFloat(rightX - 12))
                        .highPriorityGesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("waveformArea"))
                                .onChanged { value in
                                    if dragOrigin == nil {
                                        dragOrigin = range
                                        draggingSide = .right
                                        resumeAfterDrag = isPlaying
                                    }
                                    guard let origin = dragOrigin else { return }
                                    applyInteractiveRange(origin.draggingRight(byPixelDelta: Double(value.translation.width), viewportWidth: w))
                                }
                                .onEnded { _ in finishInteractiveDrag() }
                        )
                        .accessibilityLabel("鳴らし終わる位置")
                }
            }
            .coordinateSpace(name: "waveformArea")
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named("waveformArea"))
                    .onChanged { value in
                        if dragOrigin == nil {
                            dragOrigin = range
                            draggingSide = .scroll
                            resumeAfterDrag = isPlaying
                        }
                        guard let origin = dragOrigin, draggingSide == .scroll else { return }
                        applyInteractiveRange(origin.scrolling(byPixelDelta: Double(value.translation.width), viewportWidth: w))
                    }
                    .onEnded { _ in finishInteractiveDrag() }
            )
        }
        .frame(height: 132)
    }

    private func rangeHandle(isDragging: Bool, height: CGFloat, alignmentOffset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            Capsule()
                .fill(Theme.mint)
                .frame(width: 2.5, height: max(0, height - 26))
                .offset(x: alignmentOffset, y: 10)

            Circle()
                .fill(isDragging ? Theme.mint : Theme.background)
                .frame(width: 18, height: 18)
                .overlay(Circle().stroke(Theme.mint, lineWidth: 3.5))
                .scaleEffect(isDragging ? 1.2 : 1.0)
                .shadow(color: .black.opacity(0.55), radius: 4, y: 2)
                .offset(x: alignmentOffset, y: height - 26)
        }
        .frame(width: 36, height: height, alignment: .top)
        .contentShape(Rectangle())
    }

    // MARK: - 時刻・コントロール

    private var timeRow: some View {
        HStack {
            Text(Self.clock(range.startSeconds))
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(Theme.muted)
            Spacer()
            Text("\(Int(range.durationSeconds.rounded()))秒")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.09)))
            Spacer()
            Text(Self.clock(range.endSeconds))
                .font(.system(size: 13).monospacedDigit())
                .foregroundStyle(Theme.muted)
        }
    }

    private var playbackControls: some View {
        HStack(spacing: 22) {
            Button {
                let updated = range.nudged(by: -1)
                let wasPlaying = isPlaying
                range = updated
                playheadSeconds = updated.startSeconds
                if wasPlaying { startPreview() }
            } label: {
                Text("1秒前へ")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                if isPlaying { stopPreview() } else { startPreview() }
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 60, height: 60)
                    .background(Circle().fill(Color.white.opacity(0.12)))
                    .overlay(Circle().stroke(Color.white.opacity(0.20), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? "止める" : "聴いてみる")

            Button {
                let updated = range.nudged(by: 1)
                let wasPlaying = isPlaying
                range = updated
                playheadSeconds = updated.startSeconds
                if wasPlaying { startPreview() }
            } label: {
                Text("1秒後へ")
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - データ読込・操作ヘルパー・試聴

    private func load() async {
        if artwork == nil { loadedArtwork = catalog?.cover(forKey: song.key) }
        let seconds = (try? await AVURLAsset(url: song.file).load(.duration).seconds) ?? 0
        guard seconds.isFinite, seconds > 0 else { failed = true; return }
        let initialStart = initial?.startSeconds ?? 0
        let initialDuration = initial?.durationSeconds ?? min(AlarmSound.maxDuration, seconds)
        range = AlarmRangeState(totalDuration: seconds, startSeconds: initialStart, durationSeconds: initialDuration)
        playheadSeconds = range.startSeconds

        let extracted = await AudioWaveform.extract(from: song.file)
        if !Task.isCancelled { waveform = extracted }
    }

    private func sampleAmplitude(atRatio ratio: Double) -> Float {
        if !waveform.isEmpty {
            let idx = min(waveform.count - 1, max(0, Int(ratio * Double(waveform.count))))
            return waveform[idx]
        }
        // 波形読み込み中・抽出不可時のフォールバック（操作自体はすぐ開始できる）
        return 0.25
    }

    private func applyInteractiveRange(_ updated: AlarmRangeState) {
        let prevKey = Int(range.startSeconds.rounded()) * 1000 + Int(range.endSeconds.rounded())
        let nextKey = Int(updated.startSeconds.rounded()) * 1000 + Int(updated.endSeconds.rounded())
        range = updated
        if isPlaying { playheadSeconds = updated.startSeconds }
        if prevKey != nextKey, lastHapticSecond != nextKey {
            lastHapticSecond = nextKey
            let generator = hapticGenerator ?? UISelectionFeedbackGenerator()
            if hapticGenerator == nil { hapticGenerator = generator }
            generator.selectionChanged()
        }
    }

    private func finishInteractiveDrag() {
        let shouldResume = resumeAfterDrag
        dragOrigin = nil
        draggingSide = nil
        resumeAfterDrag = false
        lastHapticSecond = nil
        if shouldResume {
            startPreview()
        }
    }

    private func startPreview() {
        stopPreview()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        let start = range.startSeconds
        let end = range.endSeconds

        if let next = try? AVAudioPlayer(contentsOf: song.file) {
            next.currentTime = start
            next.play()
            player = next
        } else {
            // 動画（.mp4）のみ保存している曲など AVAudioPlayer で開けないコンテナは AVPlayer で試聴する
            let av = AVPlayer(url: song.file)
            let seekTime = CMTime(seconds: start, preferredTimescale: 600)
            av.seek(to: seekTime, toleranceBefore: .zero, toleranceAfter: .zero)
            av.play()
            fallbackPlayer = av
        }
        playheadSeconds = start
        isPlaying = true

        playbackTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                if Task.isCancelled { break }
                if let current = player {
                    guard current.isPlaying else { break }
                    let now = current.currentTime
                    playheadSeconds = min(end, max(start, now))
                    if now >= end { break }
                } else if let av = fallbackPlayer {
                    let now = av.currentTime().seconds
                    if now.isFinite {
                        playheadSeconds = min(end, max(start, now))
                        if now >= end { break }
                    }
                    if av.timeControlStatus == .paused, now >= end - 0.1 { break }
                } else {
                    break
                }
            }
            if !Task.isCancelled {
                player?.stop()
                player = nil
                fallbackPlayer?.pause()
                fallbackPlayer = nil
                isPlaying = false
                playheadSeconds = range.startSeconds
            }
        }
    }

    private func stopPreview() {
        playbackTask?.cancel()
        playbackTask = nil
        player?.stop()
        player = nil
        fallbackPlayer?.pause()
        fallbackPlayer = nil
        isPlaying = false
        playheadSeconds = range.startSeconds
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let value = Int(seconds.rounded())
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

/// 試聴の 30fps 更新で 1920px 背景ブラーを再描画しないよう分離した背景ビュー。
private struct AlarmRangeBackdrop: View, Equatable {
    let artwork: UIImage?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artwork === rhs.artwork
    }

    var body: some View {
        ZStack {
            Theme.background
            if let artwork {
                // scaledToFill() の画像が親レイアウト幅を横に押し広げないよう、Color.clear の overlay 内に収めて切り抜く
                Color.clear
                    .overlay {
                        Image(uiImage: artwork)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 34)
                            .scaleEffect(1.18)
                            .opacity(0.45)
                    }
                    .clipped()
            } else {
                RadialGradient(
                    colors: [Theme.accent.opacity(0.24), Theme.mint.opacity(0.10), Color.clear],
                    center: .init(x: 0.5, y: 0.3),
                    startRadius: 10,
                    endRadius: 340
                )
            }
            LinearGradient(
                colors: [
                    Theme.background.opacity(0.45),
                    Theme.background.opacity(0.76),
                    Theme.background.opacity(0.95)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .drawingGroup()
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}
