import AVFoundation
import CryptoKit
import SwiftUI
import VideoLingoCore

/// 화자 맞추기 창이 보여 줄 화자와 대사입니다. 번역 모드와 편집 모드가 함께 씁니다.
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

    init(speakers: [Speaker], language: String) {
        self.speakers = speakers
        self.language = language
    }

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

/// 화자의 원본 목소리를 모으고, 같은 대사를 읽은 더빙 견본을 만듭니다. 원본은 읽기만 합니다.
@MainActor @Observable
final class VoiceCompare {
    /// 견본은 한 번에 한 대사씩 만듭니다. 더빙 막대에서도 같은 작업으로 보입니다.
    static let jobID = UUID(uuidString: "6B1F0C54-0E3B-4C0B-9C55-5D0A9B1E7A01")!

    private(set) var cast: VoiceCast
    private(set) var pitches: [String: Double] = [:]
    private(set) var clips: [VoiceCast.Sample.ID: URL] = [:]
    private(set) var isReadingVoices = true
    private(set) var made: Set<URL> = []
    private(set) var problem: String?
    private(set) var playing: String?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private let scratch = FileManager.default.temporaryDirectory.appending(path: "voice-compare-\(UUID().uuidString)", directoryHint: .isDirectory)
    @ObservationIgnored private var reading: Task<Void, Never>?
    private var standardPitch: [SpeechVoice: Double] = [:]
    private var madePitch: [URL: Double] = [:]

    init(_ cast: VoiceCast) { self.cast = cast }

    // MARK: 모으기

    func load() async {
        guard reading == nil else { return }
        reading = Task { await readVoices() }
        await reading?.value
    }

    private func readVoices() async {
        let folder = scratch, samples = Self.samples
        madeAlready()
        if standardPitch.isEmpty { standardPitch = await Task.detached { Self.pitches(of: samples) }.value }
        // 외장 드라이브를 다투지 않게 하나씩 읽고, 읽는 대로 들을 수 있게 합니다.
        for speaker in cast.speakers {
            var files: [URL] = []
            for sample in speaker.samples {
                guard !Task.isCancelled else { return }
                if let known = clips[sample.id] { files.append(known); continue }
                let file = folder.appending(path: "\(UUID().uuidString).m4a")
                guard await Self.extract(sample, to: file) else { continue }
                clips[sample.id] = file
                files.append(file)
            }
            let heard = files
            let pitch = await Task.detached { VoiceMatch.pitch(heard.flatMap { Self.read($0) }, sampleRate: 16_000) }.value
            guard !Task.isCancelled else { return }
            pitches[speaker.name] = pitch
        }
        isReadingVoices = false
    }

    /// 화자가 바뀌었을 때 부릅니다. 이미 꺼낸 소리는 다시 씁니다.
    func adopt(_ next: VoiceCast) {
        stop()
        reading?.cancel()
        cast = next
        pitches = [:]
        isReadingVoices = true
        reading = Task { await readVoices() }
    }

    nonisolated static func extract(_ sample: VoiceCast.Sample, to file: URL) async -> Bool {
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
            var heard: [Double] = [], tracts: [Double] = []
            for sample in speaker.samples {
                guard !Task.isCancelled else { return [:] }
                let file = folder.appending(path: "\(done).m4a")
                if await extract(sample, to: file) {
                    let sound = read(file)
                    if let pitch = VoiceMatch.pitch(sound, sampleRate: 16_000) { heard.append(pitch) }
                    if let tract = VoiceMatch.tract(sound, sampleRate: 16_000) { tracts.append(tract) }
                }
                try? FileManager.default.removeItem(at: file)
                done += 1
                await progress(Double(done) / Double(total))
            }
            result[speaker.name] = VoiceMatch.tone(heard, tracts: tracts)
        }
        return result
    }

    nonisolated private static var samples: [SpeechVoice: URL] {
        var urls: [SpeechVoice: URL] = [:]
        for voice in SpeechVoice.allCases { urls[voice] = voice.sample }
        return urls
    }

    nonisolated private static func pitches(of samples: [SpeechVoice: URL]) -> [SpeechVoice: Double] {
        var bases: [SpeechVoice: Double] = [:]
        for base in Set(SpeechVoice.allCases.map(\.base)) { bases[base] = samples[base].flatMap { VoiceMatch.pitch(read($0), sampleRate: 16_000) } }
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
        let real = Dictionary(uniqueKeysWithValues: SpeechVoice.choices.compactMap { voice in
            sample.flatMap { madePitch[file($0, voice)] }.map { (voice, $0) }
        })
        if real.count == SpeechVoice.choices.count { return VoiceMatch.closest(to: pitch, among: real) }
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
    func isMade(_ sample: VoiceCast.Sample) -> Bool { SpeechVoice.choices.allSatisfy { made.contains(file(sample, $0)) } }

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
        reading?.cancel()
        try? FileManager.default.removeItem(at: scratch)
    }
}

/// 화자 맞추기의 두 번째 단계입니다. 원본 목소리를 더빙 목소리와 견주어 고르고 같은 사람을 합칩니다.
struct VoiceCompareView: View {
    let draft: SpeakerDraft
    let compare: VoiceCompare
    @State private var selection: Set<String>
    /// 합친 뒤에 남길 이름입니다.
    @State private var keep: String?
    @State private var chosenSample: [String: VoiceCast.Sample.ID] = [:]

    init(draft: SpeakerDraft, compare: VoiceCompare, selection: Set<String>? = nil) {
        self.draft = draft
        self.compare = compare
        _selection = State(initialValue: selection ?? Set(compare.cast.speakers.prefix(1).map(\.name)))
    }

    var body: some View {
        HStack(spacing: 0) {
            List(compare.cast.speakers, selection: $selection) { row($0).tag($0.name) }
                .listStyle(.sidebar)
                .frame(width: 220)
            Divider()
            let picked = compare.cast.speakers.filter { selection.contains($0.name) }
            if picked.count > 1 {
                ScrollView { merging(picked).padding(16) }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let current = picked.first {
                ScrollView { detail(current).padding(16) }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("화자를 고르세요", systemImage: "person.wave.2").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await RemoteWorkerPool.shared.refreshUnchecked() }
        .onChange(of: selection) { compare.stop(); keep = nil }
        .onChange(of: compare.cast.speakers.map(\.name)) { _, names in
            // 합치거나 되돌려 사라진 사람 대신 남은 사람을 고릅니다.
            if selection.isDisjoint(with: names) { selection = Set(names.prefix(1)) } else { selection.formIntersection(names) }
        }
        .onChange(of: DubbingCenter.shared.item(VoiceCompare.jobID)?.phase) { compare.settle() }
        .onDisappear { compare.stop() }
    }

    /// 대표 얼굴이 닮았고 목소리 높이도 비슷한 다른 사람입니다.
    private func alike(_ name: String) -> String? {
        guard !name.isEmpty, let face = draft.faces(ofPerson: name).first?.references.first, let pitch = compare.pitches[name] else { return nil }
        return compare.cast.speakers.map(\.name).first { other in
            guard other != name, !other.isEmpty, let theirs = draft.faces(ofPerson: other).first?.references.first, let heard = compare.pitches[other],
                  face.sample.embedding.count == theirs.sample.embedding.count, !face.sample.embedding.isEmpty else { return false }
            return abs(log2(pitch / heard)) < 0.3
                && PersonStoryEngine.cosineDistance(face.sample.embedding, theirs.sample.embedding) <= FaceBank.grouping(face.backend)
        }
    }

    private func row(_ item: VoiceCast.Speaker) -> some View {
        HStack(spacing: 8) {
            picture(draft.faces(ofPerson: item.name).first, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1)
                Text(draft.voice(ofPerson: item.name)?.title ?? String(localized: "고르지 않음")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Text(item.lines, format: .number).font(.caption.monospacedDigit()).foregroundStyle(.tertiary).help("\(item.lines)줄")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func picture(_ face: SpeakerPeopleFinder.Face?, size: CGFloat) -> some View {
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
        let face = draft.faces(ofPerson: item.name).first
        let sample = item.samples.first { $0.id == chosenSample[item.name] } ?? item.samples.first
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                picture(face, size: 96)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(item.title).font(.title2.weight(.semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                        mergeMenu(item)
                    }
                    if let pitch = compare.pitches[item.name] {
                        Text("원본 목소리 높이 약 \(Int(pitch.rounded()))Hz").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                            .help("숫자가 클수록 높은 목소리입니다. 배경 음악이 크면 정확하지 않을 수 있습니다")
                    }
                    if !item.name.isEmpty {
                        Text(face != nil ? "이 화자가 말할 때 나온 얼굴로 추정했습니다. 다른 사람이면 ‘화자 확인’에서 바꾸세요."
                             : draft.finder.progress != nil ? "말할 때 나온 얼굴을 찾는 중…" : "말하는 동안 화면에 얼굴이 나오지 않았습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let other = alike(item.name) {
                HStack(spacing: 8) {
                    Label("‘\(other)’와 얼굴과 목소리가 비슷합니다. 같은 사람일 수 있습니다.", systemImage: "person.2").font(.callout)
                    Spacer(minLength: 0)
                    Button("비교해서 합치기…") { selection = [item.name, other] }.controlSize(.small)
                }
                .padding(12)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            }
            originals(item, sample)
            candidates(item, sample)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 합치기

    @ViewBuilder private func mergeMenu(_ item: VoiceCast.Speaker) -> some View {
        let others = compare.cast.speakers.filter { $0.name != item.name && !$0.name.isEmpty }
        if !item.name.isEmpty, !others.isEmpty {
            Menu("같은 인물과 합치기", systemImage: "person.2") {
                ForEach(others) { other in
                    Button("\(other.title) · \(other.lines)줄") { selection = [item.name, other.name] }
                }
            }
            .fixedSize()
            .controlSize(.small)
            .help("한 사람이 여러 화자로 나뉘었으면 골라서 합칩니다. 왼쪽 목록에서 ⌘을 누른 채 여러 명을 골라도 됩니다")
        }
    }

    /// 여러 화자를 골랐을 때 나란히 비교하고 합칩니다.
    private func merging(_ picked: [VoiceCast.Speaker]) -> some View {
        let named = picked.filter { !$0.name.isEmpty }, target = target(named)
        let voice = target.flatMap(draft.voice(ofPerson:))
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("같은 인물인가요?").font(.title2.weight(.semibold))
                Text("얼굴을 보고 원본 목소리를 들어 본 뒤, 남길 이름을 고르고 합치세요.").font(.callout).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(named) { item in
                    if item.id != named.first?.id { Divider() }
                    HStack(spacing: 12) {
                        Button { keep = item.name } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.name == target ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(item.name == target ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                picture(draft.faces(ofPerson: item.name).first, size: 72)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).font(.headline).lineLimit(1)
                                    Text("\(item.lines)줄").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    if let pitch = compare.pitches[item.name] {
                                        Text("원본 목소리 높이 약 \(Int(pitch.rounded()))Hz").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("이 이름을 남깁니다")
                        .accessibilityAddTraits(item.name == target ? .isSelected : [])
                        ForEach(item.samples) { line in
                            playButton("원본 듣기", playing: compare.playing == "o|\(line.id)") { compare.playOriginal(line) }
                                .disabled(compare.clips[line.id] == nil)
                                .help(line.text)
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, 12)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
            if named.count < picked.count {
                Text("화자가 없는 대사는 합치지 않습니다.").font(.caption).foregroundStyle(.secondary)
            }
            if differ(named) {
                Label("목소리 높이가 많이 다릅니다. 다른 사람일 수 있으니 들어 보고 합치세요.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                Button("‘\(target ?? "")’(으)로 합치기", systemImage: "person.2") {
                    if let target {
                        draft.merge(named.map(\.name), into: target)
                        selection = [target]
                    }
                }
                .buttonStyle(.bordered)
                .disabled(named.count < 2 || draft.working != nil)
                if let voice {
                    Text("더빙 목소리: \(voice.title)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 따로 고르지 않으면 사람 이름을 붙인 화자, 그다음 대사가 많은 화자의 이름을 남깁니다.
    private func target(_ named: [VoiceCast.Speaker]) -> String? {
        if let keep, named.contains(where: { $0.name == keep }) { return keep }
        let known = named.filter { !SpeakerLines.isGeneric($0.name) }
        return (known.isEmpty ? named : known).max { $0.lines < $1.lines }?.name
    }

    private func differ(_ named: [VoiceCast.Speaker]) -> Bool {
        let heard = named.compactMap { compare.pitches[$0.name] }
        guard let low = heard.min(), let high = heard.max(), low > 0 else { return false }
        return log2(high / low) > 0.4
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
                        Button { draft.setVoice(voice, forPerson: item.name) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: draft.voice(ofPerson: item.name) == voice ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(draft.voice(ofPerson: item.name) == voice ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                Text(voice.title)
                                if voice == closest {
                                    Label("높이가 가장 비슷함", systemImage: "waveform").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(draft.voice(ofPerson: item.name) == voice ? .isSelected : [])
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
                .help(noServer ? "음성을 만들 수 있는 서버가 연결되어 있지 않습니다" : "고른 대사를 \(SpeechVoice.choices.count)가지 목소리로 읽어 봅니다")
        }
    }

    private func playButton(_ title: LocalizedStringKey, playing: Bool, _ action: @escaping () -> Void) -> some View {
        Button(playing ? "멈춤" : title, systemImage: playing ? "stop.fill" : "play.fill", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .frame(width: 20)
    }
}
