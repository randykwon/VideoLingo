import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 얼굴로 영상 찾기 정확도를 앱의 실제 스캐너와 `FaceFinder`로 채점합니다.
/// 사용법: Score <truth.json이 있는 폴더> [특징값을 저장할 폴더]
/// 점수 = 사람마다 구한 영상 목록 F1의 평균 × 100. 기준 사진에서 얼굴을 못 찾으면 0점입니다.
@main struct FaceIndexScore {
  struct Truth: Decodable {
    struct Frame: Decodable { let person: String; let mate: String?; let start: Double }
    struct Video: Decodable { let file: String; let people: [String]; let frames: [Frame] }
    let split: String, hold: Double, references: [String: String], videos: [Video]
  }
  struct Dump: Encodable { let backend: String; let references: [String: FaceSample]; let samples: [FaceSample] }

  @MainActor static func main() async throws {
    let folder = URL(filePath: CommandLine.arguments[1])
    let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: folder.appending(path: "truth.json")))
    let service = PersonRecognitionService.shared
    let backend = await service.activeBackendName()
    let began = Date()
    var references: [String: FaceSample] = [:]
    for (person, file) in truth.references {
      // 사진 주인은 가운데 있습니다. 앱에서는 얼굴이 여럿이면 사용자가 고릅니다.
      let faces = (try? await service.references(.file(URL(filePath: file)))) ?? []
      references[person] = faces.map(\.sample).min { hypot($0.faceCenterX - 0.5, $0.faceCenterY - 0.5) < hypot($1.faceCenterX - 0.5, $1.faceCenterY - 0.5) }
    }
    let step = 0.8, hold = truth.hold
    func length(_ v: Truth.Video) -> Double { Double(v.frames.count) * hold }
    let samples = try await service.scanFaces(
      sources: truth.videos.map { .init(path: folder.appending(path: $0.file).path, duration: length($0), ranges: [0...length($0)]) },
      rangeStep: step
    ).map { var s = $0; s.thumbnailJPEGData = nil; s.sourcePath = URL(filePath: s.sourcePath).lastPathComponent; return s }
    let scanned = Date().timeIntervalSince(began)
    if CommandLine.arguments.count > 2 {
      let light = references.mapValues { var s = $0; s.thumbnailJPEGData = nil; return s }
      let name = truth.split + "-" + (backend.hasPrefix("CoreML") ? "coreml" : "vision") + ".json"
      try JSONEncoder().encode(Dump(backend: backend, references: light, samples: samples))
        .write(to: URL(filePath: CommandLine.arguments[2]).appending(path: name))
    }

    let found = Dictionary(grouping: samples, by: \.sourcePath)
    var f1 = 0.0, right = 0, wrong = 0, missed = 0, perfect = 0, shown = 0, onTime = 0
    for person in truth.references.keys.sorted() {
      let want = Set(truth.videos.filter { v in v.people.contains(person) }.map(\.file))
      var got = Set<String>()
      if let reference = references[person] {
        for v in truth.videos {
          let segments = FaceFinder.segments(
            samples: found[v.file] ?? [], references: [reference.embedding],
            threshold: FaceFinderModel.baseDistance(backend), step: step, duration: length(v))
          guard !segments.isEmpty else { continue }
          got.insert(v.file)
          for s in segments where want.contains(v.file) {
            shown += 1
            if v.frames.contains(where: { ($0.person == person || $0.mate == person) && s.best >= $0.start - 0.3 && s.best < $0.start + hold + 0.3 }) { onTime += 1 }
          }
        }
      }
      let hit = got.intersection(want).count
      right += hit; wrong += got.count - hit; missed += want.count - hit
      if got == want { perfect += 1 }
      f1 += hit == 0 ? 0 : 2 * Double(hit) / Double(got.count + want.count)
    }
    let people = truth.references.count
    func percent(_ a: Int, _ b: Int) -> String { b == 0 ? "-" : String(format: "%.1f%%", 100 * Double(a) / Double(b)) }
    print("[\(truth.split)] \(backend): 점수 \(String(format: "%.1f", 100 * f1 / Double(people)))")
    print("  사람 \(people)명 × 영상 \(truth.videos.count)개 · 맞게 찾음 \(right) · 잘못 찾음 \(wrong) · 놓침 \(missed)")
    print("  정밀도 \(percent(right, right + wrong)) · 재현율 \(percent(right, right + missed)) · 목록이 완전히 맞은 사람 \(perfect)/\(people)")
    print("  장면 시각이 맞음 \(percent(onTime, shown)) · 기준 사진에서 얼굴 못 찾음 \(people - references.count) · 얼굴 표본 \(samples.count) · \(Int(scanned))초")
  }
}
