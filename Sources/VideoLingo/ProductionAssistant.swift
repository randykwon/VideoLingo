import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

@MainActor @Observable final class ProductionAssistant {
    var brief: ProductionBrief { didSet { if brief != oldValue { invalidate() } } }
    var music: AudioBGMTrack? { didSet { invalidate() } }
    var extra: [VideoClipSegment] = [] { didSet { invalidate() } }
    var lyrics: [EditableSubtitleCue] = [] { didSet { invalidate() } }
    var includeMain = true { didSet { invalidate() } }
    var useOverlay = false { didSet { invalidate() } }
    var source: VideoEditProject?
    var cut: ProductionCut?
    var status = ""
    var busy = false
    var query = ""
    var idea = ""
    var soundIdea = ""
    var outline: CreativeOutline?
    var links = false
    var guidance: String {
        let musicHint = brief.theme == .music && music == nil ? " 음악 파일을 넣거나 Suno·YouTube·무료 음악 메뉴를 여세요." : ""
        return brief.theme.guide + "." + musicHint
    }
    var player: AVPlayer?
    var previewing = false
    @ObservationIgnored var task: Task<Void, Never>?
    init(_ theme: ProductionTheme, editor: VideoEditorModel) {
        brief = .init(theme)
        if let bgm = editor.project.bgmTrack, !bgm.isMuted, bgm.volume > 0 {
            music = bgm
        } else if theme == .music {
            music = editor.project.audioTracks.first { !$0.isMuted && $0.volume > 0 && $0.linkedVideoID == nil }
        }
        links = theme == .music && music == nil
        useOverlay = theme.montage && editor.project.overlayClips.contains { !$0.isImage }
    }
    func stop() {
        task?.cancel()
        task = nil
        busy = false
        player?.pause()
        player = nil
        previewing = false
    }
    func invalidate() {
        stop()
        cut = nil
        source = nil
        status = ""
    }
    func change(_ theme: ProductionTheme) {
        outline = nil
        soundIdea = ""
        let old = brief
        var b = ProductionBrief(theme)
        b.title = old.title
        b.aspect = old.aspect
        brief = b
    }
    func inputs(_ p: VideoEditProject) -> VideoEditProject {
        var work = includeMain ? p : VideoEditProject(id: p.id, title: p.title, mediaBin: p.mediaBin)
        if brief.theme.montage && useOverlay {
            for item in p.overlayClips where !item.isImage {
                work.clips.append(
                    .init(
                        sourcePath: item.sourcePath, sourceDuration: item.sourceDuration, sourceStart: item.sourceStart,
                        sourceEnd: item.sourceEnd))
            }
        }
        work.clips += extra
        return work
    }
    func prompt() -> String {
        let length = brief.length > 0 ? brief.length : (music?.effectiveDuration ?? 0)
        return (soundIdea.isEmpty ? brief.theme.prompt : soundIdea)
            + (length.isFinite && length > 0 ? ". Target duration \(String(format: "%.1f", length)) seconds." : "")
            + (brief.title.isEmpty ? "" : " Theme: " + brief.title)
    }
    func copyPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt(), forType: .string)
        status = "음악 프롬프트를 복사했습니다. Suno에 붙여넣으세요."
    }
    func audition() {
        guard let music else { return }
        if previewing {
            player?.pause()
            previewing = false
            return
        }
        player = AVPlayer(url: URL(fileURLWithPath: music.sourcePath))
        player?.seek(to: CMTime(seconds: music.sourceStart, preferredTimescale: 600))
        player?.currentItem?.forwardPlaybackEndTime = CMTime(seconds: music.sourceEnd, preferredTimescale: 600)
        player?.play()
        previewing = true
    }
    enum Media { case audio, video, lyrics }
    func choose(_ kind: Media) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = kind == .video
        switch kind {
        case .video: panel.allowedContentTypes = [.movie, .video]
        case .audio: panel.allowedContentTypes = [.audio, .movie, .video]
        case .lyrics: panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        }
        guard panel.runModal() == .OK else { return }
        load(panel.urls, kind)
    }
    func load(_ urls: [URL], _ kind: Media) {
        guard !urls.isEmpty else { return }
        stop()
        busy = true
        status = "파일 확인 중…"
        task = Task {
            do {
                if kind == .lyrics {
                    let str = try String(contentsOf: urls[0], encoding: .utf8)
                    let cues = SubtitleParser.parse(str).map {
                        EditableSubtitleCue(startTime: $0.startTime, endTime: $0.endTime, text: $0.text)
                    }
                    guard !cues.isEmpty else { throw ProductionCut.Failure("자막 시간 정보를 읽지 못했습니다.") }
                    lyrics = cues
                } else {
                    var videos = [VideoClipSegment]()
                    for url in urls {
                        let asset = AVURLAsset(url: url)
                        let length = try await asset.load(.duration).seconds
                        guard length.isFinite, length >= 0.5,
                            try await !asset.loadTracks(withMediaType: kind == .video ? .video : .audio).isEmpty
                        else { throw ProductionCut.Failure("\(url.lastPathComponent) 파일의 트랙 또는 길이를 확인하세요.") }
                        try Task.checkCancellation()
                        if kind == .audio {
                            music = .init(sourcePath: url.path, sourceDuration: length)
                            return
                        }
                        videos.append(.init(sourcePath: url.path, sourceDuration: length))
                    }
                    extra += videos
                }
            } catch {
                if !Task.isCancelled {
                    status = error.localizedDescription
                    busy = false
                }
            }
        }
    }
    func build(_ e: VideoEditorModel) {
        e.pause()
        let original = e.project
        let work = inputs(original)
        let settings = brief
        let song = music
        let cues = lyrics
        invalidate()
        guard settings.length.isFinite, settings.length >= 0, settings.length <= 7200 else {
            status = "길이는 0~7200초로 지정하세요."
            return
        }
        guard !work.clips.isEmpty else {
            status = "먼저 영상 파일을 담아 주세요."
            return
        }
        if settings.theme == .music && song == nil {
            status = "음악을 추가하면 곡 길이와 박자에 맞춰 편집합니다."
            return
        }
        busy = true
        status = "소스 확인 및 리듬 분석 중…"
        task = Task {
            do {
                for path in Set(work.clips.map(\.sourcePath)) where !FileManager.default.fileExists(atPath: path) {
                    throw ProductionCut.Failure("원본 파일이 없습니다. " + URL(fileURLWithPath: path).lastPathComponent)
                }
                var times = [Double]()
                if let song {
                    guard song.effectiveDuration >= 0.2,
                        try await !AVURLAsset(url: URL(fileURLWithPath: song.sourcePath)).loadTracks(
                            withMediaType: .audio
                        ).isEmpty
                    else { throw ProductionCut.Failure("음악 트랙을 확인하세요.") }
                    if settings.theme.montage {
                        var analysis = work
                        analysis.bgmTrack = song
                        analysis.bgmTrack?.isMuted = false
                        analysis.bgmTrack?.volume = 1
                        analysis.bgmTrack?.timelineStart = 0
                        analysis.audioTracks = []
                        let profile = await GraphicTools.profile(
                            for: .init(.add, kind: .pulse), project: analysis, existing: nil, at: 0)
                        let offsets = (profile?.audioBeats ?? []).filter {
                            $0 >= song.sourceStart && $0 < song.sourceEnd
                        }.map { ($0 - song.sourceStart) / song.playbackRate }
                        let target =
                            settings.length > 0
                            ? settings.length : (settings.theme == .music ? song.effectiveDuration : work.totalDuration)
                        if !offsets.isEmpty {
                            var base = 0.0
                            while base < target {
                                try Task.checkCancellation()
                                times += offsets.map { $0 + base }
                                base += song.effectiveDuration
                            }
                        }
                    }
                }
                try Task.checkCancellation()
                let result = try ProductionCut.make(
                    source: work, brief: settings, music: song, beats: times, lyrics: cues)
                guard e.project == original else { throw ProductionCut.Failure("타임라인이 바뀌었습니다. 다시 구성하세요.") }
                source = original
                cut = result
                busy = false
                status = ""
                e.editChat.say(
                    "\(settings.theme.rawValue) 초안이 준비됐습니다. \(result.output.clips.count)컷, \(String(format:"%.1f",result.output.totalDuration))초입니다. 미리보기 후 적용하거나 별도 MP4로 저장할 수 있습니다."
                )
            } catch {
                if !Task.isCancelled {
                    busy = false
                    status = error.localizedDescription
                }
            }
        }
    }
    func apply(_ editor: VideoEditorModel) {
        guard let cut, source == editor.project, !editor.isExporting else {
            status = "현재 편집 상태에 맞춰 다시 구성하세요."
            return
        }
        guard editor.commitProject(cut.output, rebuildComposition: true, targetTime: 0) else {
            status = "잠긴 트랙과 연결된 음성을 확인하세요."
            return
        }
        editor.selectedClipID = cut.output.clips.first?.id
        editor.selectedGraphicID = nil
        editor.editChat.production = nil
        editor.editChat.say("타임라인에 적용했습니다. 실행 취소 한 번으로 이전 편집을 복원할 수 있습니다.", canUndoAction: true)
    }
    func save(_ editor: VideoEditorModel) {
        guard let cut, source == editor.project, !editor.isExporting else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue =
            cut.output.title.replacingOccurrences(of: "/", with: "-") + "-" + brief.theme.rawValue + ".mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let paths =
            editor.project.clips.map(\.sourcePath) + cut.output.clips.map(\.sourcePath)
            + cut.output.mixTracks.map(\.sourcePath) + editor.project.overlayClips.map(\.sourcePath)
        guard
            !paths.contains(where: {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath() == url.resolvingSymlinksInPath()
            })
        else {
            status = "원본과 다른 파일명을 사용하세요."
            return
        }
        editor.startExport(to: url, draft: cut.output)
    }
}

extension EditChat {
    func productionRequest(_ text: String, editor e: VideoEditorModel, app eApp: AppModel) -> Bool {
        let s = text.lowercased().filter { $0.isLetter || $0.isNumber }
        let musicSites = ["suno", "수노", "슈노", "유튜브", "youtube", "무료음악", "무료음원", "픽사베이", "믹스킷"]
        let asksForMusic = musicSites.contains(where: s.contains)
        if let theme = ProductionTheme.detect(text) {
            let state = production ?? ProductionAssistant(theme, editor: e)
            if state.brief.theme != theme { state.change(theme) }
            production = state
            if asksForMusic { state.links = true }
            state.idea = text
            _ = state.brief.configure(text)
            say("\(theme.rawValue) 제작을 시작합니다. " + state.guidance + " 원본 타임라인을 유지한 채 별도 초안을 만듭니다.")
            state.build(e)
            return true
        }
        if asksForMusic && (production != nil || s.contains("음악") || s.contains("음원") || s.contains("프롬프트")) {
            let state = production ?? ProductionAssistant(.music, editor: e)
            production = state
            state.links = true
            if s.contains("프롬프트") {
                say(state.prompt())
                return true
            }
            if s.contains("열어") || s.contains("띄워") {
                let site: String
                if s.contains("유튜브") || s.contains("youtube") {
                    site = "https://www.youtube.com/audiolibrary"
                } else if s.contains("믹스킷") {
                    site = "https://mixkit.co/free-stock-music/"
                } else if s.contains("수노") || s.contains("슈노") || s.contains("suno") {
                    site = "https://suno.com/create"
                } else {
                    site = "https://pixabay.com/music/"
                }
                if let url = URL(string: site) { NSWorkspace.shared.open(url) }
            }
            say("음악 메뉴를 펼쳤습니다. 곡을 고른 뒤 파일을 음악 영역에 놓으세요. 기존 다운로드도 선택할 수 있습니다.")
            return true
        }
        guard let state = production else { return false }
        if ["제작취소", "테마취소", "제작닫기", "초안버리기", "취소"].contains(s) {
            state.stop()
            production = nil
            say("초안을 닫았습니다.")
            return true
        }
        if state.busy {
            say("파일과 박자를 확인 중입니다. 중지는 제작 패널에서 선택하세요.")
            return true
        }
        if s.contains("기획안") || s.contains("촬영목록") {
            if text.count > 15 || state.idea.isEmpty { state.idea = text }
            state.generateIdea(eApp)
            return true
        }
        if ["음악추가", "음악선택", "음악가져와", "노래선택"].contains(s) {
            state.choose(.audio)
            return true
        }
        if ["영상추가", "영상선택"].contains(s) {
            state.choose(.video)
            return true
        }
        if ["가사추가", "가사선택"].contains(s) {
            state.choose(.lyrics)
            return true
        }
        if s.contains("프롬프트") {
            say(state.prompt())
            return true
        }
        if s.contains("미리보기") || s == "보여줘" {
            if let cut = state.cut, state.source == e.project {
                e.pause()
                e.deskMedia.render(cut.output, ripple: e.rippleSubtitles)
            } else {
                say("먼저 초안을 구성하세요.")
            }
            return true
        }
        if ["적용", "적용해줘", "타임라인에적용해줘", "초안적용", "타임라인적용"].contains(s) {
            say("현재 트랙을 초안으로 교체합니다. 아래 ‘타임라인 적용’에서 확인하세요.")
            return true
        }
        if s.contains("내보내") || s == "저장해줘" {
            if state.cut != nil && state.source == e.project { state.save(e) } else { say("저장할 초안을 먼저 만드세요.") }
            return true
        }
        if s.contains("다른버전") && !state.brief.theme.montage {
            say("대사 순서를 보존하는 테마입니다. 다른 분위기를 원하시면 영화, 시트콤, 다큐 중 하나를 골라 주세요.")
            return true
        }
        if s.contains("다른버전") {
            state.brief.variant += 1
        } else if !state.brief.configure(text) && !["만들어줘", "시작", "다시만들어줘", "초안생성", "초안만들어줘", "진행해줘"].contains(s) {
            say("제작 중에는 ‘제목은 여름 여행’, ‘세로 30초’, ‘빠르게’, ‘다른 버전’, ‘미리보기’라고 말해 보세요. 일반 편집은 제작 패널을 닫으면 돌아옵니다.")
            return true
        }
        state.build(e)
        return true
    }
}

struct ProductionPanel: View {
    @Bindable var state: ProductionAssistant
    let editor: VideoEditorModel
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("테마 제작", systemImage: "movieclapper").font(.headline)
                Spacer()
                Picker("테마", selection: Binding(get: { state.brief.theme }, set: { state.change($0) })) {
                    ForEach(ProductionTheme.allCases, id: \.self) { Text($0.rawValue) }
                }.labelsHidden().fixedSize()
                Button {
                    state.stop()
                    editor.editChat.production = nil
                } label: {
                    Image(systemName: "xmark.circle")
                }.help("제작 패널 닫기")
            }
            Text(state.brief.theme.guide).font(.callout).foregroundStyle(.secondary)
            IdeaControls(state: state)
            inputs
            Divider()
            soundtrack
            Divider()
            settings
            if !state.status.isEmpty { Text(state.status).foregroundStyle(.orange).textSelection(.enabled) }
            if state.cut == nil && !state.busy {
                Text("말로 설정하기 · ‘제목은 여름 여행’, ‘세로 30초’, ‘빠르게’").font(.caption).foregroundStyle(.secondary)
            }
            if state.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("중지") {
                        state.stop()
                        state.status = "중지했습니다."
                    }
                }
            } else {
                HStack {
                    Button("초안 만들기") { state.build(editor) }.buttonStyle(.borderedProminent)
                    if state.brief.theme.montage && state.cut != nil {
                        Button("다른 버전") {
                            state.brief.variant += 1
                            state.build(editor)
                        }
                    }
                }
            }
            if let cut = state.cut {
                if state.source == editor.project {
                    review(cut)
                } else {
                    Text("타임라인이 변경됐습니다. 초안을 다시 만드세요.").foregroundStyle(.orange)
                }
            }
            if editor.isExporting {
                ProgressView(value: editor.exportProgress)
                Text(editor.exportStatusMessage)
                Button("내보내기 취소") { editor.cancelExport() }
            } else if let url = editor.lastExportedURL {
                Button("최근 출력 파일 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }.font(.callout).controlSize(.small).padding(12)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
            .fixedSize(horizontal: false, vertical: true)
            .confirmationDialog("기존 타임라인을 이 초안으로 교체할까요?", isPresented: $confirm) {
                Button("초안으로 교체") { state.apply(editor) }
                Button("취소", role: .cancel) {}
            } message: {
                Text("별도 MP4 저장은 현재 편집을 유지합니다. 교체 후 실행 취소할 수 있습니다.")
            }
            .onDisappear {
                state.player?.pause()
                state.previewing = false
            }
    }
    var inputs: some View {
        let project = editor.project
        let clips = state.inputs(project).clips
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("1  영상 · \(clips.count)개").bold()
                Spacer()
                Button("영상 담기") { state.choose(.video) }
            }
            if !project.clips.isEmpty { Toggle("현재 V1 구간 사용", isOn: $state.includeMain) }
            if state.brief.theme.montage && project.overlayClips.contains(where: { !$0.isImage }) {
                Toggle("추가 채널도 메인 컷으로 사용", isOn: $state.useOverlay)
            }
            if !project.mediaBin.isEmpty {
                Menu("미디어 보관함에서 담기") {
                    ForEach(project.mediaBin.filter { !$0.isImage }) { item in
                        Button(item.displayName) {
                            state.extra.append(
                                .init(
                                    sourcePath: item.sourcePath, sourceDuration: item.duration,
                                    sourceStart: item.inPoint,
                                    sourceEnd: item.outPoint > item.inPoint ? item.outPoint : item.duration))
                        }
                    }
                }
            }
            ForEach(state.extra) { item in
                HStack {
                    Text(item.displayName).lineLimit(1)
                    Spacer()
                    Button("빼기") { state.extra.removeAll { $0.id == item.id } }
                }
            }
            if clips.isEmpty { Text("영상 파일을 선택하거나 여기에 놓으세요.").foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                guard urls.allSatisfy(\.isFileURL) else { return false }
                state.load(urls, .video)
                return true
            }
    }
    var soundtrack: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(state.brief.theme == .music ? "2  음악 · 필수" : "2  음악 · 선택").bold()
                Spacer()
                Button("파일 선택") { state.choose(.audio) }
            }
            if let song = state.music {
                Text(song.displayName + " · " + VideoEditorModel.formatTimestamp(song.effectiveDuration)).lineLimit(2)
                HStack {
                    Button(state.previewing ? "듣기 중지" : "미리 듣기") {
                        editor.pause()
                        state.audition()
                    }
                    Button("빼기") { state.music = nil }
                }
            }
            Menu("프로젝트·다운로드에서 선택") {
                ForEach(editor.project.mixTracks) { item in Button(item.displayName) { state.music = item } }
                ForEach(state.inputs(editor.project).clips) { item in
                    Button("원본 전체 음원 · " + item.displayName) {
                        state.load([URL(fileURLWithPath: item.sourcePath)], .audio)
                    }
                }
                Divider()
                ForEach(YouTubeDownloadManager.shared.items.filter { $0.outputFilePath != nil }.prefix(50)) { item in
                    if let path = item.outputFilePath {
                        Button("다운로드 · " + item.title) { state.load([URL(fileURLWithPath: path)], .audio) }
                    }
                }
            }
            DisclosureGroup("Suno · YouTube · 무료 음악", isExpanded: $state.links) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(state.prompt()).textSelection(.enabled).font(.caption)
                    HStack {
                        Button("프롬프트 복사") { state.copyPrompt() }
                        Link("Suno 열기", destination: URL(string: "https://suno.com/create")!)
                    }
                    TextField("음악 검색어 · 예: upbeat pop", text: $state.query)
                    Link("YouTube 오디오 보관함", destination: URL(string: "https://www.youtube.com/audiolibrary")!)
                    HStack {
                        Link(
                            "YouTube 검색",
                            destination: URL(string: "https://www.youtube.com/results")!.appending(queryItems: [
                                .init(
                                    name: "search_query",
                                    value: state.query.isEmpty ? state.brief.theme.rawValue + " BGM" : state.query)
                            ]))
                        Link(
                            "Pixabay",
                            destination: URL(string: "https://pixabay.com/music/search/")!.appending(
                                component: state.query))
                        Link("Mixkit", destination: URL(string: "https://mixkit.co/free-stock-music/")!)
                    }
                    Text("사이트에서 사용 범위와 출처 표시 조건을 확인하세요. 사용 가능한 음원을 내려받아 이곳에 놓거나 파일 선택으로 담으세요.").foregroundStyle(
                        .secondary)
                }.padding(.top, 4)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first, url.isFileURL else { return false }
                state.load([url], .audio)
                return true
            }
    }
    var settings: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("3  연출과 출력").bold()
            TextField(state.brief.theme == .ad ? "제품명" : "작품 제목", text: $state.brief.title)
            TextField(state.brief.theme == .music ? "아티스트" : "핵심 문구", text: $state.brief.subtitle)
            TextField(state.brief.theme == .ad ? "구매 안내 · 마지막 문구" : "엔딩 문구", text: $state.brief.ending)
            Picker("화면", selection: $state.brief.aspect) {
                ForEach(VideoEditAspectPreset.allCases) { Text($0.title).tag($0) }
            }
            HStack {
                Text("길이")
                TextField("초", value: $state.brief.length, format: .number).frame(width: 54)
                Text("초")
                Menu("빠른 설정") {
                    Button("전체 길이") { state.brief.length = 0 }
                    ForEach([15, 30, 60, 90], id: \.self) { n in Button("\(n)초") { state.brief.length = Double(n) } }
                }
            }
            Text(state.brief.theme == .music ? "0초는 전곡 · 음악보다 길게 늘리지 않습니다." : "0초는 영상 전체 길이입니다.").font(.caption)
                .foregroundStyle(.secondary)
            if state.brief.theme.montage {
                Picker("컷 속도", selection: $state.brief.rhythm) {
                    Text("느리게").tag(1.5)
                    Text("보통").tag(1.0)
                    Text("빠르게").tag(0.65)
                }.pickerStyle(.segmented)
            }
            if state.brief.theme.montage || state.brief.theme == .sitcom {
                Toggle("테마 강조 효과", isOn: $state.brief.accents)
            }
            HStack {
                Button("가사·자막 SRT / VTT") { state.choose(.lyrics) }
                if !state.lyrics.isEmpty { Button("\(state.lyrics.count)줄 빼기") { state.lyrics = [] } }
            }
        }
    }
    func review(_ cut: ProductionCut) -> some View {
        let p = cut.output
        return VStack(alignment: .leading, spacing: 7) {
            Divider()
            Text("4  검토 · " + VideoEditorModel.formatTimestamp(p.totalDuration)).bold()
            Text("\(p.clips.count)컷 · \(cut.beatCount)박 · 자막 \(p.totalCueCount)줄 · 그래픽 \(p.graphicLayers.count)개")
            ForEach(cut.notes, id: \.self) { Text($0).foregroundStyle(.secondary) }
            DisclosureGroup("컷 구성 확인") {
                ForEach(EditTimelineEngine.clipPlacements(in: p.clips).prefix(50), id: \.clip.id) { placement in
                    Text(
                        "\(VideoEditorModel.formatTimestamp(placement.timelineStart))  \(placement.clip.displayName) · 원본 \(VideoEditorModel.formatTimestamp(placement.clip.sourceStart))"
                    ).lineLimit(1).font(.caption.monospacedDigit())
                }
                if p.clips.count > 50 { Text("처음 50컷 표시") }
            }
            RenderControls(editor: editor, project: p)
            Text("5  완성 · H.264 MP4 · 최대 1080p").bold()
            HStack {
                Button("별도 MP4 저장") { state.save(editor) }.buttonStyle(.borderedProminent)
                Button("타임라인 적용") { confirm = true }
            }.disabled(editor.isExporting)
        }
    }
}
