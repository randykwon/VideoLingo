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
        /// 얼굴 뱅크에서 알아본 사람입니다.
        let known: FaceBank.Person?
        let references: [PersonRecognitionService.Reference]
    }

    let cast: VoiceCast
    /// 0~1. 끝나면 nil입니다.
    private(set) var progress: Double? = 0
    private(set) var matches: [String: SpeakerPeople.Match] = [:]
    private(set) var faces: [String: [Face]] = [:]
    private(set) var tones: [String: VoiceTone] = [:]

    init(_ cast: VoiceCast) { self.cast = cast }

    func load() async {
        var sightings: [SpeakerPeople.Sighting] = [], references: [PersonRecognitionService.Reference] = [], checked: [String: Int] = [:]
        let total = Double(max(1, cast.speakers.reduce(0) { $0 + $1.samples.count })), video = cast.speakers.lazy.flatMap(\.samples).first?.source
        let frames = video.map(SpeechFrames.init)
        var frame = 0
        for speaker in cast.speakers {
            for sample in speaker.samples {
                guard !Task.isCancelled else { return }
                frame += 1
                if let shot = await frames?.shot(from: sample.start, to: sample.end) {
                    checked[speaker.name, default: 0] += 1
                    for (reference, lips) in shot {
                        sightings.append(.init(face: .init(speaker: speaker.name, frame: frame, embedding: reference.sample.embedding, quality: reference.sample.captureQuality), lips: lips))
                        references.append(reference)
                    }
                }
                progress = Double(frame) / total * 0.75
            }
        }
        let heard = await VoiceCompare.tones(of: cast, among: Set(cast.speakers.map(\.name))) { self.progress = 0.75 + $0 * 0.25 }
        guard !Task.isCancelled else { return }
        await show(sightings, references: references, checked: checked, tones: heard)
    }

    /// 모은 것으로 화자마다 인물을 고릅니다.
    func show(_ sightings: [SpeakerPeople.Sighting], references: [PersonRecognitionService.Reference], checked: [String: Int], tones: [String: VoiceTone]) async {
        let found = await Task.detached { SpeakerPeople.match(sightings, checked: checked, tones: tones) }.value
        var faces: [String: [Face]] = [:]
        for (speaker, match) in found {
            for candidate in match.candidates.prefix(5) {
                let own = candidate.faces.map { references[$0] }
                guard let jpeg = own[0].sample.thumbnailJPEGData else { continue }
                let known = await FaceBankManager.shared.person(like: own)
                faces[speaker, default: []].append(Face(id: candidate.id, jpeg: jpeg, candidate: candidate, known: known, references: own))
            }
        }
        guard !Task.isCancelled else { return }
        self.tones = tones
        self.faces = faces
        matches = found
        progress = nil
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
