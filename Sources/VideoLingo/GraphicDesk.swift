import SwiftUI
import VideoLingoCore

enum GraphicTools {
    static func profile(
        for command: GraphicCommand, project: VideoEditProject, existing: VideoEditSignalProfile?, at time: Double
    ) async -> VideoEditSignalProfile? {
        guard command.kind == .pulse, command.mode == .add,
            let hit = EditTimelineEngine.locate(timelineTime: command.time ?? time, in: project.clips)
        else { return existing }
        var clip = hit.placement.clip
        if let music = project.mixTracks.first(where: {
            !$0.isMuted && $0.volume > 0 && $0.effectiveDuration > 0.01 && $0.timelineStart < project.totalDuration
                && ($0.isLooping || $0.timelineEnd > (command.time ?? time))
        }) {
            clip = VideoClipSegment(
                sourcePath: music.sourcePath, sourceDuration: music.sourceDuration,
                sourceStart: music.sourceStart, sourceEnd: music.sourceEnd)
        }
        if let existing, existing.sourcePath == clip.sourcePath, !existing.audioBeats.isEmpty { return existing }
        var marks = [Double]()
        var piece = clip
        while piece.sourceStart < clip.sourceEnd && !Task.isCancelled {
            piece.sourceEnd = min(clip.sourceEnd, piece.sourceStart + 12)
            let values = await EditorWaveformExtractor.shared.extractWaveform(for: piece, bucketCount: 320)
            if values.count > 4 {
                for i in 3..<(values.count - 1) {
                    let t = piece.sourceStart + Double(i) * piece.trimmedSourceDuration / Double(values.count)
                    let mean = (values[i - 3] + values[i - 2] + values[i - 1]) / 3
                    if values[i] > 0.08 && values[i] > mean * 1.25 && values[i] >= values[i + 1]
                        && t - (marks.last ?? -1) > 0.21
                    {
                        marks.append(t)
                    }
                }
            }
            piece.sourceStart = piece.sourceEnd
        }
        return .init(sourcePath: clip.sourcePath, duration: clip.sourceDuration, audioBeats: marks)
    }
    static func track(_ layer: GraphicLayer, in project: VideoEditProject) async throws -> GraphicLayer {
        guard let hit = EditTimelineEngine.locate(timelineTime: layer.start, in: project.clips),
            !hit.placement.clip.isReversed
        else { throw VideoLingoError.modelUnavailable("정방향 클립에서 추적할 수 있습니다.") }
        let c = hit.placement.clip
        var g = layer
        g.duration = min(g.duration, hit.placement.timelineEnd - g.start, 30 / c.playbackRate)
        let points = try await DynamicTrackingService.trackObject(
            sourcePath: c.sourcePath, sourceStart: hit.sourceTime, timelineStart: 0,
            duration: g.duration * c.playbackRate, initialCenterX: g.x, initialCenterY: g.y)
        guard points.count > 1 else { throw VideoLingoError.modelUnavailable("추적할 물체 위에 그래픽 중심을 놓아 주세요.") }
        g.tracking = points.map { .init(time: $0.time / c.playbackRate, x: $0.x, y: $0.y, scale: $0.scale) }
        return g
    }
}

extension VideoEditorModel {
    func addGraphic(_ g: GraphicLayer) {
        mutateProject { $0.graphicLayers.append(g) }
        selectedGraphicID = g.id
    }
    func replaceGraphic(_ g: GraphicLayer) {
        guard let i = project.graphicLayers.firstIndex(where: { $0.id == g.id }), !project.graphicLayers[i].locked,
            project.graphicLayers[i] != g
        else { return }
        mutateProject { $0.graphicLayers[i] = g }
    }
    func focusGraphic(_ g: GraphicLayer) {
        desk = .graphics
        showInspector = true
        selectedGraphicID = g.id
        drawingGraphic = false
        if !g.active(currentTime) { seek(to: g.start) }
    }
}

struct GraphicRows {
    var row: [UUID: Int] = [:]
    var height: CGFloat
    init(_ layers: [GraphicLayer]) {
        var ends = [Double]()
        for layer in layers.sorted(by: { $0.start < $1.start }) {
            let n = ends.firstIndex(where: { $0 <= layer.start }) ?? ends.count
            if n == ends.count { ends.append(layer.end) } else { ends[n] = layer.end }
            row[layer.id] = n
        }
        height = CGFloat(max(1, ends.count) * 32)
    }
}

struct GraphicLane: View {
    let editor: VideoEditorModel
    let pps: CGFloat
    let width: CGFloat
    @State private var moving: UUID?
    @State private var offset = 0.0
    var body: some View {
        let rows = GraphicRows(editor.project.graphicLayers)
        ZStack(alignment: .topLeading) {
            Color.teal.opacity(0.05)
            ForEach(editor.project.graphicLayers) { g in
                let selected = g.id == editor.selectedGraphicID
                Text((g.locked ? "▣ " : "") + g.kind.rawValue)
                    .font(.caption2.bold()).lineLimit(1).padding(.horizontal, 5)
                    .frame(width: max(4, g.duration * pps), height: 25, alignment: .leading)
                    .background(.teal.opacity(g.hidden ? 0.14 : 0.55), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(.white.opacity(selected ? 1 : 0.2)))
                    .contentShape(Rectangle())
                    .onTapGesture { editor.focusGraphic(g) }
                    .gesture(
                        DragGesture(minimumDistance: 3, coordinateSpace: .global).onChanged { v in
                            guard !g.locked else { return }
                            moving = g.id
                            offset = v.translation.width
                        }.onEnded { _ in
                            var copy = g
                            copy.start = max(0, min(editor.duration - g.duration, g.start + offset / pps))
                            offset = 0
                            moving = nil
                            editor.replaceGraphic(copy)
                            editor.focusGraphic(copy)
                        }
                    )
                    .offset(
                        x: g.start * pps + (moving == g.id ? offset : 0),
                        y: CGFloat(rows.row[g.id, default: 0] * 32 + 3)
                    ).zIndex(selected ? 1 : 0)
            }
        }.frame(width: width, height: rows.height).clipped()
    }
}

struct GraphicDesk: View {
    @Bindable var editor: VideoEditorModel
    @Environment(AppModel.self) private var appModel
    @SettingStorage("graphic.saved.v1") private var data = Data()
    @State private var category = "자막"
    @State private var busy = false
    @State private var proposals: [PictureProposal] = []
    @State private var source: VideoEditProject?
    var templates: [GraphicLayer] { (try? JSONDecoder().decode([GraphicLayer].self, from: data)) ?? [] }
    func save(_ items: [GraphicLayer]) { if let d = try? JSONEncoder().encode(items) { data = d } }
    func insert(_ kind: GraphicKind) {
        editor.drawingGraphic = kind == .pen
        if kind == .pen { return }
        var cmd = GraphicCommand(.add, kind: kind)
        if kind == .pop || kind == .bubble {
            cmd.text =
                editor.project.subtitleTracks.filter(\.isVisible).flatMap(\.cues).first {
                    $0.startTime <= editor.currentTime && editor.currentTime < $0.endTime
                }?.text
        }
        perform(cmd)
    }
    func perform(_ command: GraphicCommand) {
        busy = true
        let p = editor.project
        let t = editor.currentTime
        Task {
            defer { busy = false }
            let profile = await GraphicTools.profile(
                for: command, project: p, existing: editor.lastSignalProfile, at: t)
            guard editor.project == p else { return }
            var next = p
            var id = editor.selectedGraphicID
            editor.graphicNotice = command.apply(to: &next, at: t, selected: &id, profile: profile) ?? ""
            if next != p, editor.commitProject(next, rebuildComposition: false) { editor.selectedGraphicID = id }
        }
    }
    /// 추천 목록만 만듭니다. 편집은 적용을 눌러야 바뀝니다.
    func recommend() {
        proposals = []
        editor.graphicNotice = ""
        editor.findPictures(appModel: appModel) { picks, note in
            let p = editor.project
            source = p
            let pictures = PictureDirector.plan(p, picks: picks)
            let known = Dictionary(pictures.map { ($0.start, $0.line) }, uniquingKeysWith: { a, _ in a })
            let clips = pictures.filter { if case .bRoll = $0.content { true } else { false } }
            proposals = (clips + p.recommendations(profile: editor.lastSignalProfile, picks: picks).map {
                .init(.graphic($0), line: $0.kind.isPicture ? known[$0.start] ?? "" : "")
            }).sorted { $0.start < $1.start }
            editor.graphicNotice = proposals.isEmpty ? "새로 추천할 장면이 없습니다." : note ?? ""
        }
    }
    func duplicate(_ item: GraphicLayer) {
        var g = item
        g.id = UUID()
        g.locked = false
        g.hidden = false
        g.start = editor.currentTime
        g.duration = min(g.duration, editor.duration - g.start)
        if g.duration > 0 { editor.addGraphic(g) }
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("그래픽", systemImage: "square.3.layers.3d").font(.headline)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("음성 편집") { editor.desk = .chat }
                }
                Picker("분류", selection: $category) { ForEach(["자막", "강조", "그림", "보정·인물", "방송·음악"], id: \.self) { Text($0) } }
                    .labelsHidden().pickerStyle(.segmented)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92))]) {
                    ForEach(GraphicKind.allCases.filter { $0.category == category }, id: \.self) { kind in
                        Button {
                            insert(kind)
                        } label: {
                            Text(kind.rawValue).frame(maxWidth: .infinity)
                        }.disabled(busy || editor.duration <= 0)
                    }
                }
                if editor.drawingGraphic {
                    Button("손그림 종료") { editor.drawingGraphic = false }.buttonStyle(.borderedProminent)
                }
                if !templates.isEmpty {
                    Menu("내 템플릿") {
                        ForEach(templates) { g in
                            Button(g.kind.rawValue + " · " + String(g.text.prefix(16))) { duplicate(g) }
                        }
                        Menu("삭제") {
                            ForEach(templates) { g in
                                Button(g.kind.rawValue + " · " + String(g.text.prefix(16))) {
                                    save(templates.filter { $0.id != g.id })
                                }
                            }
                        }
                    }
                }
                if !editor.graphicNotice.isEmpty { Text(editor.graphicNotice).foregroundStyle(.orange) }
                if category == "자막" { GraphicTiming(editor: editor) }
                Divider()
                if !editor.project.graphicLayers.isEmpty {
                    Menu("레이어 \(editor.project.graphicLayers.count)개") {
                        ForEach(editor.project.graphicLayers.reversed()) { g in
                            Button(
                                "\(VideoEditorModel.formatTimestamp(g.start)) · \(g.kind.rawValue) \(g.kind.usesText ? g.text:"")"
                            ) { editor.focusGraphic(g) }
                        }
                    }
                }
                if let i = editor.project.graphicLayers.firstIndex(where: { $0.id == editor.selectedGraphicID }) {
                    let g = editor.project.graphicLayers[i]
                    HStack {
                        Text(g.kind.rawValue).bold()
                        Spacer()
                        Button {
                            editor.mutateProject { $0.graphicLayers[i].hidden.toggle() }
                        } label: {
                            Image(systemName: g.hidden ? "eye.slash" : "eye")
                        }.help("표시 전환")
                        Button {
                            editor.mutateProject { $0.graphicLayers[i].locked.toggle() }
                        } label: {
                            Image(systemName: g.locked ? "lock" : "lock.open")
                        }.help("잠금 전환")
                        Button {
                            editor.mutateProject { $0.graphicLayers.remove(at: i) }
                            editor.selectedGraphicID = nil
                        } label: {
                            Image(systemName: "trash")
                        }.disabled(g.locked).help("레이어 삭제")
                    }
                    GraphicProperties(editor: editor, g: g).id(g.id).disabled(g.locked)
                    HStack {
                        Button("복제") { duplicate(g) }
                        Button("맨 앞으로") {
                            editor.mutateProject {
                                $0.graphicLayers.remove(at: i)
                                $0.graphicLayers.append(g)
                            }
                        }.disabled(g.locked)
                        Button("템플릿 저장") {
                            var copy = g
                            copy.id = UUID()
                            copy.tracking = []
                            save(templates + [copy])
                            editor.graphicNotice = "내 템플릿에 저장했습니다."
                        }.disabled(g.kind == .pulse)
                    }
                }
                Divider()
                HStack {
                    Button(editor.pictureTask == nil ? "장면별 추천" : "추천 취소") {
                        if let task = editor.pictureTask { task.cancel() } else { recommend() }
                    }
                    .help("숫자·비교·장소를 말하는 대사에는 그래프와 핀, 맞는 B-Roll을, 나머지 장면에는 효과를 추천합니다. 적용하기 전에는 바뀌지 않습니다.")
                    Button("모두 적용") {
                        editor.addPictures(proposals)
                        proposals = []
                    }.disabled(proposals.isEmpty || source != editor.project)
                }
                if !editor.pictureStatus.isEmpty {
                    Text(editor.pictureStatus).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if source == editor.project {
                    ForEach(proposals) { g in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 4) {
                                Button("\(VideoEditorModel.formatTimestamp(g.start)) · \(g.title)") {
                                    editor.seek(to: g.start)
                                }
                                if !g.line.isEmpty {
                                    Text(g.line).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Button("제외") { proposals.removeAll { $0.id == g.id } }
                        }
                    }
                }
                Text("인물 분리·보정·돋보기는 렌더 미리보기에서 확인하세요. 비트 강조는 BGM·오디오 트랙을 우선하고 없으면 원본의 강한 박자를 사용합니다.").foregroundStyle(
                    .secondary
                )
                .fixedSize(horizontal: false, vertical: true)
                RenderControls(editor: editor, project: editor.project)
            }.padding(12)
        }.controlSize(.small)
    }
}

private struct GraphicProperties: View {
    let editor: VideoEditorModel
    let g: GraphicLayer
    @State private var tracking = false
    func bind<T>(_ key: WritableKeyPath<GraphicLayer, T>) -> Binding<T> {
        Binding(
            get: { g[keyPath: key] },
            set: { v in
                var next = g
                next[keyPath: key] = v
                next.duration = min(next.duration, editor.duration - next.start)
                editor.replaceGraphic(next)
            })
    }
    /// 그래프 값 하나. 비율은 0~100, 나머지는 0 이상입니다.
    func figure<T>(_ i: Int, _ key: WritableKeyPath<GraphicFigure, T>) -> Binding<T> {
        Binding(
            get: { (g.figures ?? [])[i][keyPath: key] },
            set: { v in
                var next = g
                next.figures?[i][keyPath: key] = v
                guard let value = next.figures?[i].value, value.isFinite, value >= 0, g.kind != .gauge || value <= 100 else { return }
                editor.replaceGraphic(next)
            })
    }
    func field(
        _ title: String, _ key: WritableKeyPath<GraphicLayer, Double>, _ range: ClosedRange<Double>,
        _ step: Double = 0.05
    ) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField(
                title,
                value: Binding(
                    get: { g[keyPath: key] },
                    set: { v in
                        if v.isFinite { bind(key).wrappedValue = min(range.upperBound, max(range.lowerBound, v)) }
                    }), format: .number.precision(.fractionLength(2))
            ).frame(width: 70)
            Stepper(title, value: bind(key), in: range, step: step).labelsHidden()
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let figures = g.figures {
                ForEach(figures.indices, id: \.self) { i in
                    HStack {
                        if figures.count > 1 { TextField("이름", text: figure(i, \.label)) } else { Text("값") }
                        TextField("값", value: figure(i, \.value), format: .number).frame(width: 90)
                        Text(figures[i].unit)
                    }
                }
            }
            if g.kind.usesText { TextField(g.kind.isPicture ? "이름표" : "문구", text: bind(\.text), axis: .vertical).lineLimit(1...4) }
            if ![GraphicKind.adjust, .mono, .blur, .person].contains(g.kind) {
                HStack {
                    ForEach(GraphicInk.allCases, id: \.self) { ink in
                        let value = Int(ink.hex.dropFirst(), radix: 16) ?? 0
                        Button {
                            bind(\.ink).wrappedValue = ink
                        } label: {
                            Circle().fill(
                                Color(
                                    red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255,
                                    blue: Double(value & 255) / 255)
                            )
                            .frame(width: 18, height: 18).overlay(
                                Circle().stroke(.primary, lineWidth: g.ink == ink ? 2 : 0.25))
                        }.buttonStyle(.plain).help(ink.rawValue)
                    }
                }
            }
            field("시작 초", \.start, 0...max(0, editor.duration - 0.1), 0.1)
            field("길이 초", \.duration, 0.01...max(0.01, editor.duration - g.start), 0.1)
            field("불투명도", \.opacity, 0...1)
            if g.kind == .adjust {
                field("밝기", \.brightness, -1...1)
                field("대비", \.contrastValue, 0.5...1.8)
                field("채도", \.saturation, 0...2)
                field("색온도", \.warmthValue, -1...1)
                field("흐림", \.blur, 0...40, 1)
            } else {
                field("크기", \.scale, 0.1...4)
                field("회전", \.angle, -180...180, 5)
                if ![GraphicKind.mono, .blur, .person].contains(g.kind) {
                    HStack {
                        Button(tracking ? "추적 중…" : "객체 추적") {
                            tracking = true
                            let p = editor.project
                            Task {
                                defer { tracking = false }
                                do {
                                    let copy = try await GraphicTools.track(g, in: p)
                                    guard p == editor.project else { return }
                                    editor.replaceGraphic(copy)
                                    editor.graphicNotice = "추적 \(copy.tracking.count)개 지점 · 원본 한 클립 최대 30초"
                                } catch { editor.graphicNotice = error.localizedDescription }
                            }
                        }.disabled(tracking)
                        if !g.tracking.isEmpty { Button("추적 해제") { bind(\.tracking).wrappedValue = [] } }
                    }
                }
            }
        }
    }
}

private struct GraphicTiming: View {
    let editor: VideoEditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button("화자별 색상 적용") {
                var p = editor.project
                var id: UUID?
                editor.graphicNotice =
                    GraphicCommand(.speakers).apply(to: &p, at: editor.currentTime, selected: &id, profile: nil) ?? ""
                if p != editor.project { editor.commitProject(p, rebuildComposition: false) }
            }
            if let ti = editor.project.subtitleTracks.firstIndex(where: {
                $0.isVisible && $0.cues.contains(where: active)
            }),
                let ci = editor.project.subtitleTracks[ti].cues.firstIndex(where: active)
            {
                let cue = editor.project.subtitleTracks[ti].cues[ci]
                let words = cue.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                TextField(
                    "화자 이름",
                    text: Binding(
                        get: { cue.speaker ?? "" },
                        set: { v in editor.mutateProject { $0.subtitleTracks[ti].cues[ci].speaker = v } }))
                if words.count > 1 {
                    Text("단어 시작 위치 · 재생 헤드를 맞춘 후 단어를 누르세요").foregroundStyle(.secondary).fixedSize(
                        horizontal: false, vertical: true)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 72))]) {
                        ForEach(words.indices, id: \.self) { i in
                            let marks =
                                cue.wordStarts?.count == words.count
                                ? cue.wordStarts ?? [] : words.indices.map { Double($0) / Double(words.count) }
                            Button("\(words[i]) \(String(format:"%.2f",marks[i]*cue.duration))") {
                                var next = marks
                                let f = (editor.currentTime - cue.startTime) / cue.duration
                                guard i > 0, f > next[i - 1] else {
                                    editor.graphicNotice = "이전 단어보다 뒤에 지정하세요."
                                    return
                                }
                                next[i] = f
                                if i + 1 < words.count && next[i + 1] <= f {
                                    for j in i + 1..<words.count {
                                        next[j] = f + (1 - f) * Double(j - i) / Double(words.count - i)
                                    }
                                }
                                editor.mutateProject { $0.subtitleTracks[ti].cues[ci].wordStarts = next }
                                editor.graphicNotice = ""
                            }.disabled(i == 0)
                        }
                    }
                    Button("단어 타이밍 초기화") { editor.mutateProject { $0.subtitleTracks[ti].cues[ci].wordStarts = nil } }
                        .disabled(cue.wordStarts == nil)
                }
            } else {
                Text("자막 구간에서 화자와 단어 타이밍을 편집하세요.").foregroundStyle(.secondary)
            }
        }
    }
    func active(_ cue: EditableSubtitleCue) -> Bool {
        cue.startTime <= editor.currentTime && editor.currentTime < cue.endTime
    }
}
