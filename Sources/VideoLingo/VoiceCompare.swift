import AVFoundation
import CryptoKit
import SwiftUI
import VideoLingoCore

/// 비교 창이 보여 줄 화자와 대사입니다. 번역 모드와 편집 모드가 함께 씁니다.
struct VoiceCast: Identifiable, Sendable {
    struct Sample: Identifiable, Sendable, Equatable {
        /// 원본 영상 파일 안의 시각입니다.
        let source: URL
        let start: Double
        let end: Double
        /// 더빙이 읽을 글입니다.
        let text: String
        var id: String { "\(source.path)|\(start)" }
    }
    struct Speaker: Identifiable, Sendable {
        let name: String
        let lines: Int
        let samples: [Sample]
        var id: String { name }
        var title: String { name.isEmpty ? String(localized: "화자 없음") : name }
    }

    let id = UUID()
    let speakers: [Speaker]
    let language: String

    /// `locate`는 대사의 시각을 원본 파일과 그 안의 시각으로 바꿉니다. 바꿀 수 없는 대사는 뺍니다.
    init(lines: [DubbingLine], language: String, limit: Int = 3, locate: (DubbingLine) -> (url: URL, start: Double, end: Double)?) {
        let counts = Dictionary(lines.map { ($0.speaker ?? "", 1) }, uniquingKeysWith: +)
        let usable = lines.filter { locate($0) != nil }
        self.language = language
        speakers = SpeakerLines.sorted(Set(counts.keys)).map { name in
            Speaker(name: name, lines: counts[name] ?? 0, samples: VoiceMatch.samples(for: name, in: usable, limit: limit).compactMap { line in
                locate(line).map { Sample(source: $0.url, start: $0.start, end: min($0.end, $0.start + 10), text: line.text) }
            })
        }
    }
}

/// 화자의 얼굴과 원본 목소리를 모으고, 같은 대사를 읽은 더빙 견본을 만듭니다. 원본은 읽기만 합니다.
@MainActor @Observable
final class VoiceCompare {
    struct Face: Identifiable, Sendable, Equatable {
        let id: Int
        let jpeg: Data
    }
    /// 견본은 한 번에 한 대사씩 만듭니다. 더빙 막대에서도 같은 작업으로 보입니다.
    static let jobID = UUID(uuidString: "6B1F0C54-0E3B-4C0B-9C55-5D0A9B1E7A01")!

    let cast: VoiceCast
    private(set) var faces: [String: [Face]] = [:]
    private(set) var isFindingFaces = true
    private(set) var pitches: [String: Double] = [:]
    private(set) var clips: [VoiceCast.Sample.ID: URL] = [:]
    private(set) var isReadingVoices = true
    private(set) var made: Set<URL> = []
    private(set) var problem: String?
    private(set) var playing: String?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private let scratch = FileManager.default.temporaryDirectory.appending(path: "voice-compare-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var standardPitch: [SpeechVoice: Double] = [:]
    private var madePitch: [URL: Double] = [:]

    init(_ cast: VoiceCast) { self.cast = cast }

    // MARK: 모으기

    func load() async {
        async let faces: Void = findFaces()
        async let voices: Void = readVoices()
        _ = await (faces, voices)
    }

    private func readVoices() async {
        let folder = scratch, samples = Self.samples
        madeAlready()
        standardPitch = await Task.detached { Self.pitches(of: samples) }.value
        // 외장 드라이브를 다투지 않게 하나씩 읽고, 읽는 대로 들을 수 있게 합니다.
        for speaker in cast.speakers {
            var files: [URL] = []
            for sample in speaker.samples {
                guard !Task.isCancelled else { return }
                let file = folder.appending(path: "\(UUID().uuidString).m4a")
                guard await Self.extract(sample, to: file) else { continue }
                clips[sample.id] = file
                files.append(file)
            }
            let heard = files
            pitches[speaker.name] = await Task.detached {
                VoiceMatch.pitch(heard.flatMap { Self.read($0) }, sampleRate: 16_000)
            }.value
        }
        isReadingVoices = false
    }

    private func findFaces() async {
        #if DEBUG
        if !shownFaces.isEmpty { isFindingFaces = false; return }
        #endif
        var sightings: [VoiceMatch.Sighting] = [], pictures: [Data] = [], frame = 0
        let backend = await PersonRecognitionService.shared.activeBackendName()
        for speaker in cast.speakers {
            for sample in speaker.samples {
                for part in [0.3, 0.7] {
                    guard !Task.isCancelled else { return }
                    frame += 1
                    guard let image = await PersonRecognitionService.frame(url: sample.source, at: sample.start + (sample.end - sample.start) * part, exact: true),
                          let found = try? await PersonRecognitionService.shared.references(.frame(image)) else { continue }
                    for face in found {
                        guard let jpeg = face.sample.thumbnailJPEGData else { continue }
                        sightings.append(.init(speaker: speaker.name, frame: frame, embedding: face.sample.embedding, quality: face.sample.captureQuality))
                        pictures.append(jpeg)
                    }
                }
            }
            // 다른 화자를 더 볼수록 누구 얼굴인지 분명해져 볼 때마다 다시 고릅니다.
            let ranked = VoiceMatch.faces(sightings, threshold: FaceBank.grouping(backend))
            faces = ranked.mapValues { $0.prefix(4).map { Face(id: $0, jpeg: pictures[$0]) } }
        }
        isFindingFaces = false
    }

    /// 앞의 것부터 큰 얼굴로 보여 줍니다. 추정이 틀렸을 때 사용자가 바꿉니다.
    func chooseFace(_ face: Face, for speaker: String) {
        guard let index = faces[speaker]?.firstIndex(of: face) else { return }
        faces[speaker]?.swapAt(0, index)
    }

    #if DEBUG
    /// 얼굴이 있을 때의 화면만 보기 위한 검사용 상태입니다.
    func pretend(_ pictures: [String: [Data]]) {
        shownFaces = pictures.mapValues { $0.enumerated().map { Face(id: $0.offset, jpeg: $0.element) } }
        faces = shownFaces
    }
    @ObservationIgnored private var shownFaces: [String: [Face]] = [:]
    #endif

    nonisolated private static func extract(_ sample: VoiceCast.Sample, to file: URL) async -> Bool {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let length = max(0.3, sample.end - sample.start)
        if (try? await AudioRescue.extract(from: sample.source, start: sample.start, duration: length, to: file)) != nil { return true }
        // ffmpeg가 없으면 macOS로 꺼냅니다.
        guard !Task.isCancelled, let session = AVAssetExportSession(asset: AVURLAsset(url: sample.source), presetName: AVAssetExportPresetAppleM4A) else { return false }
        try? FileManager.default.removeItem(at: file)
        session.timeRange = CMTimeRange(start: CMTime(seconds: sample.start, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        return (try? await session.export(to: file, as: .m4a)) != nil
    }

    // MARK: 높이

    /// 화자마다 대사 여러 줄의 높이를 재서 남녀를 가립니다. 외장 드라이브를 다투지 않게 하나씩 읽습니다.
    nonisolated static func tones(of cast: VoiceCast, among names: Set<String>, progress: @MainActor (Double) -> Void) async -> [String: VoiceTone] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "voice-tone-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let speakers = cast.speakers.filter { names.contains($0.name) }, total = max(1, speakers.reduce(0) { $0 + $1.samples.count })
        var done = 0, result: [String: VoiceTone] = [:]
        for speaker in speakers {
            var heard: [Double] = []
            for sample in speaker.samples {
                guard !Task.isCancelled else { return [:] }
                let file = folder.appending(path: "\(done).m4a")
                if await extract(sample, to: file), let pitch = VoiceMatch.pitch(read(file), sampleRate: 16_000) { heard.append(pitch) }
                try? FileManager.default.removeItem(at: file)
                done += 1
                await progress(Double(done) / Double(total))
            }
            result[speaker.name] = VoiceMatch.tone(heard)
        }
        return result
    }

    nonisolated private static var samples: [SpeechVoice: URL] {
        var urls: [SpeechVoice: URL] = [:]
        for voice in SpeechVoice.allCases {
            urls[voice] = Bundle.main.url(forResource: "voice_\(voice.base.rawValue)", withExtension: "wav", subdirectory: "RemoteWorker")
        }
        return urls
    }

    nonisolated private static func pitches(of samples: [SpeechVoice: URL]) -> [SpeechVoice: Double] {
        var bases: [SpeechVoice: Double] = [:]
        for base in [SpeechVoice.woman, .man] { bases[base] = samples[base].flatMap { VoiceMatch.pitch(read($0), sampleRate: 16_000) } }
        var result: [SpeechVoice: Double] = [:]
        for voice in SpeechVoice.allCases { result[voice] = bases[voice.base].map { $0 * pow(2, voice.cents / 1200) } }
        return result
    }

    /// 16kHz 모노로 읽습니다.
    nonisolated private static func read(_ url: URL) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(file.length) / file.processingFormat.sampleRate * 16_000) + 4096)
        else { return [] }
        nonisolated(unsafe) let source = file
        var error: NSError?
        converter.convert(to: output, error: &error) { count, status in
            guard source.framePosition < source.length, let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: count),
                  (try? source.read(into: buffer)) != nil, buffer.frameLength > 0 else { status.pointee = .endOfStream; return nil }
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(output.frameLength)))
    }

    /// 원본과 높이가 가장 가까운 목소리입니다. 이 Mac의 목소리는 앱에 든 견본과 달라 대사 견본을 만든 뒤에만 견줍니다.
    func closest(for speaker: String, sample: VoiceCast.Sample?) -> SpeechVoice? {
        guard let pitch = pitches[speaker] else { return nil }
        let real = Dictionary(uniqueKeysWithValues: SpeechVoice.allCases.compactMap { voice in
            sample.flatMap { madePitch[file($0, voice)] }.map { (voice, $0) }
        })
        if real.count == SpeechVoice.allCases.count { return VoiceMatch.closest(to: pitch, among: real) }
        return DubbingServer.chosen == .remote ? VoiceMatch.closest(to: pitch, among: standardPitch) : nil
    }

    // MARK: 견본 만들기

    static var folder: URL? { (try? AppPaths())?.root.appending(path: "VoiceSamples", directoryHint: .isDirectory) }

    /// 같은 대사, 언어, 만드는 곳이면 전에 만든 견본을 다시 씁니다.
    func file(_ sample: VoiceCast.Sample, _ voice: SpeechVoice) -> URL {
        let remote = DubbingServer.chosen == .remote, engine = remote ? SpeechEngine.chosen.cacheID + "|" : ""
        let key = SHA256.hash(data: Data("\(engine)\(remote)|\(voice.rawValue)|\(cast.language)|\(sample.text)".utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return (Self.folder ?? scratch).appending(path: "\(key).\(remote ? "wav" : "m4a")")
    }

    var job: DubbingCenter.Item? { DubbingCenter.shared.item(Self.jobID).flatMap { $0.isActive ? $0 : nil } }
    func isMade(_ sample: VoiceCast.Sample) -> Bool { SpeechVoice.allCases.allSatisfy { made.contains(file(sample, $0)) } }

    /// 전에 만든 견본을 찾고, 오래된 견본은 지웁니다.
    private func madeAlready() {
        guard let folder = Self.folder else { return }
        let old = Date.now.addingTimeInterval(-14 * 86_400)
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .now
            if date < old, ["wav", "m4a"].contains(file.pathExtension) { try? FileManager.default.removeItem(at: file) }
        }
        for speaker in cast.speakers { for sample in speaker.samples { refresh(sample) } }
    }

    func refresh(_ sample: VoiceCast.Sample) {
        let files = SpeechVoice.allCases.map { file(sample, $0) }.filter { !made.contains($0) && FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        made.formUnion(files)
        Task {
            let found = await Task.detached { files.map { ($0, VoiceMatch.pitch(Self.read($0), sampleRate: 16_000)) } }.value
            for (file, pitch) in found { madePitch[file] = pitch }
        }
    }

    func make(_ sample: VoiceCast.Sample) {
        guard job == nil, let paths = try? AppPaths() else { return }
        problem = nil
        let lines = SpeechVoice.choices.map { SpeechLine(text: sample.text, language: cast.language, voice: $0, file: file(sample, $0)) }
        DubbingCenter.shared.dismiss(Self.jobID)
        DubbingCenter.shared.enqueue(.init(
            id: Self.jobID, video: sample.source, options: ProcessingOptions(targetLanguages: [cast.language]), paths: paths, lines: lines,
            onLines: { [weak self] in
                self?.refresh(sample)
                if let self, !isMade(sample) { problem = String(localized: "견본을 모두 만들지는 못했습니다. 다시 누르면 남은 것만 만듭니다.") }
                return String(localized: "목소리 견본을 만들었습니다")
            }, title: String(localized: "목소리 견본")))
    }

    /// 실패한 까닭은 창에 보여 주고, 견본 작업은 더빙 막대에 남기지 않습니다.
    func settle() {
        guard let item = DubbingCenter.shared.item(Self.jobID), !item.isActive else { return }
        if item.phase == .failed { problem = item.message }
        DubbingCenter.shared.dismiss(Self.jobID)
    }

    // MARK: 듣기

    private typealias Part = (url: URL, cents: Double)

    private func original(_ sample: VoiceCast.Sample) -> Part? { clips[sample.id].map { ($0, 0) } }
    private func dubbed(_ sample: VoiceCast.Sample?, _ voice: SpeechVoice) -> Part? {
        if let sample, made.contains(file(sample, voice)) { return (file(sample, voice), 0) }
        return Self.samples[voice].map { ($0, voice.cents) }
    }

    func playOriginal(_ sample: VoiceCast.Sample) { toggle("o|\(sample.id)", [original(sample)]) }
    func play(_ voice: SpeechVoice, _ sample: VoiceCast.Sample?) { toggle("v|\(voice.rawValue)", [dubbed(sample, voice)]) }
    /// 원본을 들려준 뒤 바로 더빙 목소리를 들려줍니다.
    func playBoth(_ voice: SpeechVoice, _ sample: VoiceCast.Sample) { toggle("b|\(voice.rawValue)", [original(sample), dubbed(sample, voice)]) }

    private func toggle(_ id: String, _ parts: [Part?]) {
        let same = playing == id
        stop()
        guard !same else { return }
        playing = id
        playback = Task {
            for part in parts.compactMap(\.self) {
                guard let length = start(part) else { continue }
                try? await Task.sleep(for: .seconds(length + 0.35))
                if Task.isCancelled { return }
            }
            stop()
        }
    }

    private func start(_ part: Part) -> Double? {
        engine?.stop()
        guard let file = try? AVAudioFile(forReading: part.url), file.length > 0 else { return nil }
        let engine = AVAudioEngine(), player = AVAudioPlayerNode(), pitch = AVAudioUnitTimePitch(), format = file.processingFormat
        pitch.pitch = Float(part.cents)
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
        guard (try? engine.start()) != nil else { return nil }
        let frames = min(file.length, AVAudioFramePosition(format.sampleRate * 10))
        player.scheduleSegment(file, startingFrame: 0, frameCount: AVAudioFrameCount(frames), at: nil)
        player.play()
        self.engine = engine
        return Double(frames) / format.sampleRate
    }

    func stop() {
        playback?.cancel()
        playback = nil
        engine?.stop()
        engine = nil
        playing = nil
    }

    func close() {
        stop()
        try? FileManager.default.removeItem(at: scratch)
    }
}

/// 화자의 얼굴과 원본 목소리를 더빙 목소리와 견주어 고르는 창입니다.
struct VoiceCompareView: View {
    /// 고르면 곧바로 바뀌어 보이도록 그릴 때마다 읽습니다.
    let voices: () -> [String: SpeechVoice]
    let choose: (SpeechVoice, String) -> Void
    @State private var compare: VoiceCompare
    @State private var speaker: String?
    @State private var chosenSample: [String: VoiceCast.Sample.ID] = [:]
    @Environment(\.dismiss) private var dismiss

    init(cast: VoiceCast, voices: @escaping () -> [String: SpeechVoice], choose: @escaping (SpeechVoice, String) -> Void) {
        self.voices = voices
        self.choose = choose
        _compare = State(initialValue: VoiceCompare(cast))
        _speaker = State(initialValue: cast.speakers.first?.name)
    }

    #if DEBUG
    /// 이미 모은 것으로 화면만 보기 위한 검사용입니다.
    init(compare: VoiceCompare, voices: [String: SpeechVoice]) {
        self.voices = { voices }
        choose = { _, _ in }
        _compare = State(initialValue: compare)
        _speaker = State(initialValue: compare.cast.speakers.first?.name)
    }
    #endif

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("원본과 비교해서 목소리 고르기").font(.title3.weight(.semibold))
                Text("화자의 얼굴을 보고 원본 목소리와 더빙 목소리를 번갈아 들어 보세요.").font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Divider()
            HStack(spacing: 0) {
                List(compare.cast.speakers, selection: $speaker) { row($0).tag($0.name) }
                    .listStyle(.sidebar)
                    .frame(width: 220)
                Divider()
                if let current = compare.cast.speakers.first(where: { $0.name == speaker }) {
                    ScrollView { detail(current).padding(16) }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("화자를 고르세요", systemImage: "person.wave.2").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                Text("고른 목소리는 다음 더빙부터 적용됩니다. 모두 만들어 낸 목소리이며 원본 목소리를 복제하지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("완료") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 780, height: 620)
        .task { await compare.load() }
        .task { await RemoteWorkerPool.shared.refreshUnchecked() }
        .onChange(of: speaker) { compare.stop() }
        .onChange(of: DubbingCenter.shared.item(VoiceCompare.jobID)?.phase) { compare.settle() }
        .onDisappear { compare.close() }
    }

    private func row(_ item: VoiceCast.Speaker) -> some View {
        HStack(spacing: 8) {
            picture(compare.faces[item.name]?.first, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1)
                Text(voices()[item.name]?.title ?? String(localized: "고르지 않음")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(item.lines, format: .number).font(.caption.monospacedDigit()).foregroundStyle(.tertiary).help("\(item.lines)줄")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func picture(_ face: VoiceCompare.Face?, size: CGFloat) -> some View {
        Group {
            if let face, let image = NSImage(data: face.jpeg) {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.45)).foregroundStyle(.tertiary)
                    .frame(width: size, height: size).background(.quaternary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * 0.2))
        .accessibilityHidden(true)
    }

    private func detail(_ item: VoiceCast.Speaker) -> some View {
        let faces = compare.faces[item.name] ?? []
        let sample = item.samples.first { $0.id == chosenSample[item.name] } ?? item.samples.first
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                picture(faces.first, size: 128)
                VStack(alignment: .leading, spacing: 8) {
                    Text(item.title).font(.title2.weight(.semibold))
                    if let pitch = compare.pitches[item.name] {
                        Text("원본 목소리 높이 약 \(Int(pitch.rounded()))Hz").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            .help("숫자가 클수록 높은 목소리입니다. 배경 음악이 크면 정확하지 않을 수 있습니다")
                    }
                    if faces.isEmpty {
                        Text(compare.isFindingFaces ? "말할 때 나온 얼굴을 찾는 중…" : "말하는 동안 화면에 얼굴이 나오지 않았습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(faces.count > 1 ? "이 화자가 말할 때 나온 얼굴로 추정했습니다. 다른 사람이면 눌러서 바꾸세요." : "이 화자가 말할 때 나온 얼굴로 추정했습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            ForEach(faces.dropFirst()) { face in
                                Button { compare.chooseFace(face, for: item.name) } label: { picture(face, size: 44) }
                                    .buttonStyle(.plain)
                                    .help("이 얼굴이 화자입니다")
                                    .accessibilityLabel("이 얼굴이 화자입니다")
                            }
                        }
                    }
                }
            }
            originals(item, sample)
            candidates(item, sample)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func originals(_ item: VoiceCast.Speaker, _ sample: VoiceCast.Sample?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("원본 목소리").font(.headline)
            if item.samples.isEmpty {
                Text("들려줄 만한 대사가 없습니다.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(item.samples) { line in
                let ready = compare.clips[line.id] != nil
                HStack(spacing: 8) {
                    playButton("원본 듣기", playing: compare.playing == "o|\(line.id)") { compare.playOriginal(line) }
                        .disabled(!ready)
                        .help(ready ? "이 대사를 원본 목소리로 듣습니다" : compare.isReadingVoices ? "원본에서 소리를 꺼내는 중입니다" : "원본에서 소리를 꺼내지 못했습니다")
                    Button { chosenSample[item.name] = line.id } label: {
                        HStack(spacing: 8) {
                            Text(VideoEditorModel.formatTimestamp(line.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(line.text).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 0)
                            if line.id == sample?.id, item.samples.count > 1 {
                                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("비교에 쓰는 대사")
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("이 대사로 비교합니다")
                }
            }
        }
    }

    private func candidates(_ item: VoiceCast.Speaker, _ sample: VoiceCast.Sample?) -> some View {
        let closest = compare.closest(for: item.name, sample: sample)
        let isReal = sample.map(compare.isMade) == true
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("더빙 목소리").font(.headline)
                Spacer()
                if let sample { sampleControls(sample) }
            }
            Text(isReal ? "위에서 고른 대사를 읽은 견본입니다."
                 : DubbingServer.chosen == .remote ? "지금은 앱에 든 견본 문장입니다. 같은 대사로 들으려면 견본을 만드세요."
                 : "지금은 앱에 든 견본 문장입니다. 이 Mac에서 만드는 목소리와 다르니 대사 견본을 만들어 들어 보세요.")
                .font(.caption).foregroundStyle(.secondary)
            if let problem = compare.problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            VStack(spacing: 0) {
                ForEach(SpeechVoice.choices) { voice in
                    if voice != SpeechVoice.choices.first { Divider() }
                    HStack(spacing: 8) {
                        Button { choose(voice, item.name) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: voices()[item.name] == voice ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(voices()[item.name] == voice ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                Text(voice.title)
                                if voice == closest {
                                    Label("높이가 가장 비슷함", systemImage: "waveform").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(voices()[item.name] == voice ? .isSelected : [])
                        if let sample {
                            Button("원본과 이어 듣기", systemImage: compare.playing == "b|\(voice.rawValue)" ? "stop.fill" : "arrow.left.arrow.right") {
                                compare.playBoth(voice, sample)
                            }
                            .disabled(compare.clips[sample.id] == nil)
                            .help("원본 대사를 들려준 뒤 바로 이 목소리를 들려줍니다")
                        }
                        playButton("듣기", playing: compare.playing == "v|\(voice.rawValue)") { compare.play(voice, sample) }
                            .help("이 목소리만 듣습니다")
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        }
    }

    @ViewBuilder private func sampleControls(_ sample: VoiceCast.Sample) -> some View {
        let noServer = DubbingServer.chosen == .remote && RemoteWorkerPool.shared.speechWorkers().isEmpty
        if let job = compare.job {
            ProgressView(value: min(1, max(0, job.progress))).frame(width: 90)
            Text(job.phase == .waiting ? String(localized: "앞의 더빙이 끝나면 시작합니다") : job.message)
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
            Button("중단", role: .cancel) { DubbingCenter.shared.stop(VoiceCompare.jobID) }
                .controlSize(.small)
                .disabled(job.phase == .stopping)
        } else if !compare.isMade(sample) {
            Button("이 대사로 견본 만들기", systemImage: "waveform.badge.plus") { compare.make(sample) }
                .controlSize(.small)
                .disabled(noServer)
                .help(noServer ? "음성을 만들 수 있는 서버가 연결되어 있지 않습니다" : "고른 대사를 여섯 가지 목소리로 읽어 봅니다")
        }
    }

    private func playButton(_ title: LocalizedStringKey, playing: Bool, _ action: @escaping () -> Void) -> some View {
        Button(playing ? "멈춤" : title, systemImage: playing ? "stop.fill" : "play.fill", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(width: 20)
    }
}
