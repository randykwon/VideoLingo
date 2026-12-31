import AVFoundation
import SwiftUI
import Vision
import VideoLingoCore

/// 화자마다 대사 몇 줄을 골라 얼굴, 입 움직임, 목소리 높이를 모으고 화면의 누구인지 추정합니다. 원본은 읽기만 합니다.
@MainActor @Observable
final class SpeakerPeopleFinder {
    struct Face: Identifiable {
        let id: Int
        let jpeg: Data
        let candidate: SpeakerPeople.Candidate
        /// 인물 뱅크에서 알아본 사람입니다.
        let known: FaceBank.Person?
        /// 편집 모드의 인물 스캔에서 찾아 둔 사람입니다.
        var scanned: RecognizedPerson?
        let references: [PersonRecognitionService.Reference]
    }

    let cast: VoiceCast
    /// 인물 스캔 결과입니다. 번역 모드에서는 비어 있습니다.
    let people: [RecognizedPerson]
    /// 0~1. 끝나면 nil입니다.
    private(set) var progress: Double? = 0
    private(set) var matches: [String: SpeakerPeople.Match] = [:]
    private(set) var faces: [String: [Face]] = [:]
    private(set) var tones: [String: VoiceTone] = [:]

    /// 화자마다 얼굴이 보이는 대사를 이만큼 찾으면 그만 찾습니다.
    private static let enough = 16

    /// 이미 본 대사입니다. 열쇠는 `VoiceCast.Sample.id`입니다.
    @ObservationIgnored private let seen: [String: [(PersonRecognitionService.Reference, Double?)]]

    /// 대사마다 다시 맞추며 입 움직임으로 확인한 얼굴입니다. 모두가 늘 함께 나오는 영상에서는 이것이 더 정확합니다.
    /// 같은 사람의 얼굴이 여러 묶음이면 `centers`도 여럿입니다.
    struct Link { let centers: [[Float]]; let confidence: SpeakerPeople.Confidence }
    @ObservationIgnored private let links: [String: Link]

    init(_ cast: VoiceCast, people: [RecognizedPerson] = [], seen: [String: [(PersonRecognitionService.Reference, Double?)]] = [:], links: [String: Link] = [:]) {
        self.links = links
        self.cast = cast
        self.people = people
        self.seen = seen
    }

    func load() async {
        var sightings: [SpeakerPeople.Sighting] = [], references: [PersonRecognitionService.Reference] = [], checked: [String: Int] = [:]
        // 편집 타임라인에는 영상이 여럿일 수 있습니다.
        let videos = Set(cast.speakers.flatMap(\.samples).map(\.source)), frames = Dictionary(uniqueKeysWithValues: videos.map { ($0, SpeechFrames($0)) })
        var frame = 0
        for (number, speaker) in cast.speakers.enumerated() {
            var visible = 0
            let samples = Self.spread(speaker.samples), known = samples.filter { seen[$0.id] != nil }
            for (index, sample) in (known + samples.filter { seen[$0.id] == nil }).enumerated() where visible < Self.enough {
                guard !Task.isCancelled else { return }
                frame += 1
                var shot = seen[sample.id]
                if shot == nil { shot = await frames[sample.source]?.shot(from: sample.start, to: sample.end) }
                if let shot {
                    checked[speaker.name, default: 0] += 1
                    if !shot.isEmpty { visible += 1 }
                    for (reference, lips) in shot {
                        sightings.append(.init(face: .init(speaker: speaker.name, frame: frame, embedding: reference.sample.embedding, quality: reference.sample.captureQuality), lips: lips))
                        references.append(reference)
                    }
                }
                let part = max(Double(index + 1) / Double(speaker.samples.count), Double(visible) / Double(Self.enough))
                progress = (Double(number) + part) / Double(cast.speakers.count) * 0.75
            }
        }
        // 목소리 높이는 대사 여덟 줄이면 충분합니다.
        let voices = VoiceCast(cast, limit: 8)
        let heard = await VoiceCompare.tones(of: voices, among: Set(cast.speakers.map(\.name))) { self.progress = 0.75 + $0 * 0.25 }
        guard !Task.isCancelled else { return }
        await show(sightings, references: references, checked: checked, tones: heard)
    }

    /// 앞부분만 보고 끝나지 않도록 영상 곳곳에 멀리 떨어진 대사부터 봅니다.
    static func spread<T>(_ items: [T]) -> [T] {
        var order: [Int] = [], step = max(1, items.count)
        var seen = Set<Int>()
        while order.count < items.count {
            for index in stride(from: step / 2, to: items.count, by: step) where seen.insert(index).inserted { order.append(index) }
            if step == 1 { for index in items.indices where seen.insert(index).inserted { order.append(index) } }
            step = max(1, step / 2)
        }
        return order.map { items[$0] }
    }

    /// 모은 것으로 화자마다 인물을 고릅니다.
    func show(_ sightings: [SpeakerPeople.Sighting], references: [PersonRecognitionService.Reference], checked: [String: Int], tones: [String: VoiceTone]) async {
        let threshold = FaceBank.grouping(references.first?.backend ?? "CoreML")
        var found = await Task.detached { SpeakerPeople.match(sightings, checked: checked, tones: tones, threshold: threshold) }.value
        for (speaker, link) in links {
            guard var match = found[speaker] else { continue }
            let far = match.candidates.map { candidate in
                FaceBank.center(candidate.faces.map { references[$0].sample.embedding }).flatMap { center in link.centers.map { PersonStoryEngine.cosineDistance(center, $0) }.min() } ?? .infinity
            }
            guard let best = far.indices.min(by: { far[$0] < far[$1] }), far[best] <= threshold else { continue }
            // AI가 같은 사람이라고 확인한 얼굴은 하나로 보여 줍니다.
            let same = link.centers.count > 1 ? far.indices.filter { $0 != best && far[$0] <= threshold } : []
            let first = SpeakerPeople.Candidate.joined(([best] + same).map { match.candidates[$0] })
            match.candidates = [first].compactMap { $0 } + match.candidates.indices.filter { $0 != best && !same.contains($0) }.map { match.candidates[$0] }
            match.confidence = tones[speaker]?.isMixed == true ? .low : max(link.confidence, best == 0 ? match.confidence : .none)
            match.sameAs = nil
            found[speaker] = match
        }
        var faces: [String: [Face]] = [:]
        for (speaker, match) in found {
            for candidate in match.candidates.prefix(5) {
                let own = candidate.faces.map { references[$0] }
                guard let jpeg = own[0].sample.thumbnailJPEGData else { continue }
                let known = await FaceBankManager.shared.person(like: own)
                faces[speaker, default: []].append(Face(id: candidate.id, jpeg: jpeg, candidate: candidate, known: known,
                                                      scanned: EditorSpeakers.person(like: own.map(\.sample.embedding), backend: own[0].backend, among: people), references: own))
            }
        }
        guard !Task.isCancelled else { return }
        self.tones = tones
        self.faces = faces
        matches = found
        progress = nil
    }
}

@MainActor extension VoiceCast {
    /// 화자마다 대사를 `limit`줄까지만 남깁니다.
    init(_ other: VoiceCast, limit: Int) {
        speakers = other.speakers.map { Speaker(name: $0.name, lines: $0.lines, samples: Array(SpeakerPeopleFinder.spread($0.samples).prefix(limit))) }
        language = other.language
    }
}

/// 대사 한 줄에서 얼굴과 입 움직임을 봅니다.
struct SpeechFrames: @unchecked Sendable {
    private let url: URL
    private let generator: AVAssetImageGenerator

    init(_ url: URL) {
        self.url = url
        generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
    }

    /// 화면을 읽지 못하면 nil, 얼굴이 없으면 빈 목록입니다. 입 움직임은 같은 자리의 얼굴을 세 번 넘게 봤을 때만 잽니다.
    func shot(from start: Double, to end: Double) async -> [(PersonRecognitionService.Reference, Double?)]? {
        let middle = (start + end) / 2
        guard let image = await frame(at: middle) else { return nil }
        guard let found = try? await PersonRecognitionService.shared.references(.frame(image)), !found.isEmpty else { return [] }
        var mouths = [await Self.mouths(in: image)]
        // 말할 때 입은 1초에 네댓 번 여닫습니다. 그보다 촘촘히 봅니다.
        for step in [-0.36, -0.24, -0.12, 0.12, 0.24, 0.36] where middle + step >= start && middle + step <= end {
            guard !Task.isCancelled else { return nil }
            if let image = await frame(at: middle + step) { mouths.append(await Self.mouths(in: image)) }
        }
        return found.map { reference in
            let sample = reference.sample, side = sample.faceArea.squareRoot()
            let open = mouths.compactMap { shot in
                shot.map { ($0, hypot($0.x - sample.faceCenterX, $0.y - sample.faceCenterY)) }.filter { $0.1 < side * 0.5 }.min { $0.1 < $1.1 }?.0.open
            }
            return (reference, open.count >= 4 ? Self.spread(open) : nil)
        }
    }

    private func frame(at seconds: Double) async -> CGImage? {
        if let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image { return image }
        return await PersonRecognitionService.frame(url: url, at: seconds, exact: true)
    }

    private struct Mouth: Sendable { let x, y, open: Double }

    /// 입술 안쪽이 벌어진 정도를 얼굴 높이에 대한 비율로 잽니다.
    @concurrent private static func mouths(in image: CGImage) async -> [Mouth] {
        let request = VNDetectFaceLandmarksRequest()
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil else { return [] }
        return (request.results ?? []).compactMap { face in
            guard let lips = face.landmarks?.innerLips?.normalizedPoints, let low = lips.map(\.y).min(), let high = lips.map(\.y).max() else { return nil }
            return Mouth(x: face.boundingBox.midX, y: face.boundingBox.midY, open: Double(high - low))
        }
    }

    static func spread(_ values: [Double]) -> Double {
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }
}
