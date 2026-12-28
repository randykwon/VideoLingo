import AppKit
import CoreImage
import VideoLingoCore

@testable import VAutoLang

/// 숫자·비교·장소를 그림으로 보여 주는 기능을 확인합니다: 그림이 실제로 그려지는지, 채팅과 버튼으로 들어가고 되돌아가는지.
/// 서버 주소를 인자로 주면(CHECK=PictureDirection caption-split.sh 모델) 진짜 모델이 고른 그림도 봅니다.
/// SHOTS에 폴더를 주면 그린 그림을 PNG로 남깁니다.
@main struct PictureDirectionCheck {
  /// 대사, 어울리는 그림(여럿이면 그중 하나), 그려야 할 값.
  static let lines: [(String, [GraphicKind?], [Double])] = [
    ("작년에는 가입자가 30만 명이었는데 올해는 50만 명이 됐습니다", [.bars], [300_000, 500_000]),
    ("설문에 답한 사람 가운데 72퍼센트가 재택근무를 원했습니다", [.gauge], [72]),
    ("덕분에 매출이 35% 늘었습니다", [.count], [35]),
    ("저희는 지난주에 부산에서 촬영을 했습니다", [.place], []),
    ("서울은 25도, 부산은 28도였고 관객은 1만 2천 명이었습니다", [.count, .place, .bars, nil], [25, 28, 12_000]),
    ("일반 요금제는 9,900원이고 프리미엄은 15,900원입니다", [.bars], [9_900, 15_900]),
    ("한 명만 더 오면 바로 시작할게요", [nil], []),
    ("새 배터리는 충전 속도가 세 배 빠릅니다", [.count], [3]),
    ("이 방에는 의자가 열 개 있는데 신경 쓰지 마세요", [nil, .count], [10]),
    ("전체 예산의 절반을 광고에 썼습니다", [.gauge], [50]),
    ("커피 소비량은 한국이 367잔, 세계 평균이 161잔입니다", [.bars, .count, .place, nil], [367, 161]),
    ("학생 열 명 중 세 명은 아침을 먹지 않습니다", [nil], []),
    ("불량률이 8%에서 2%로 줄었습니다", [.bars], [8, 2]),
  ]

  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failures += 1 } }

    // 1) 그림마다 그려지는지, 자라는지, 화면 밖으로 나가지 않는지.
    let shots = ProcessInfo.processInfo.environment["SHOTS"].map { URL(fileURLWithPath: $0) }
    func layer(_ kind: GraphicKind, _ figures: [GraphicFigure], _ text: String, trend: Int? = nil) -> GraphicLayer {
      var g = GraphicLayer(kind, start: 0, duration: 4)
      (g.figures, g.text, g.trend, g.x, g.y) = (figures.isEmpty ? nil : figures, text, trend, 0.78, 0.32)
      return g
    }
    let samples: [(String, GraphicLayer)] = [
      ("gauge", layer(.gauge, [.init(value: 72, unit: "%")], "재택근무")),
      ("bars2", layer(.bars, [.init("작년", value: 300_000, unit: "명"), .init("올해", value: 500_000, unit: "명")], "")),
      ("bars4", layer(.bars, [.init("서울", value: 41, unit: "%"), .init("경기도", value: 28, unit: "%"), .init("부산광역시", value: 9, unit: "%"), .init("그 밖의 지역", value: 22, unit: "%")], "가입자 지역")),
      ("up", layer(.count, [.init(value: 35, unit: "%")], "매출", trend: 1)),
      ("down", layer(.count, [.init(value: 125_000_000, unit: "원")], "제작 비용", trend: -1)),
      ("place", layer(.place, [], "부산 해운대")),
    ]
    func pixels(_ image: CGImage) -> [UInt8] { image.dataProvider.flatMap { $0.data as Data? }.map { [UInt8]($0) } ?? [] }
    for (name, g) in samples {
      for (shape, size) in [("wide", CGSize(width: 960, height: 540)), ("tall", CGSize(width: 540, height: 960))] {
        var g = g
        if shape == "tall" { (g.x, g.y) = (0.5, 0.24) }
        guard let image = GraphicPaint.image([g], size: size, t: 2), let early = GraphicPaint.image([g], size: size, t: 0.3) else {
          check(false, "\(name) \(shape) 그리기"); continue
        }
        let row = image.bytesPerRow, data = pixels(image), w = Int(size.width), h = Int(size.height)
        func solid(_ x: Int, _ y: Int) -> Bool { data[y * row + x * 4 + 3] > 8 }
        let edge = (0..<w).contains { solid($0, 0) || solid($0, h - 1) } || (0..<h).contains { solid(0, $0) || solid(w - 1, $0) }
        check(!edge && data.contains { $0 > 0 } && data != pixels(early), "\(name) \(shape): 그려지고 움직이고 화면 안에 있음")
        guard let shots else { continue }
        // 내보내기와 같은 합성으로 배경 위에 올립니다.
        let base = CIImage(color: CIColor(red: 0.35, green: 0.45, blue: 0.4)).cropped(to: CGRect(origin: .zero, size: size))
        let out = try GraphicCompositor().render(base, at: 2, layers: [g])
        if let cg = CIContext().createCGImage(out, from: base.extent) {
          try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: shots.appendingPathComponent("\(name)-\(shape).png"))
        }
      }
    }

    // 2) 채팅으로 넣고 한 번에 되돌리기. 서버가 없으면 앱의 규칙으로 고릅니다.
    let app = AppModel(autoloadLastVideo: false), editor = app.editor
    let live = CommandLine.arguments.count > 1
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = live ? CommandLine.arguments[1] : "http://127.0.0.1:9/v1"
    editor.aiEditPreference.customModel = "local"
    let chat = editor.editChat
    chat.speakReplies = false; chat.proactive = false; chat.autoApply = true
    var project = VideoEditProject(clips: [.init(sourcePath: "/nonexistent.mp4", sourceDuration: Double(lines.count) * 9 + 1)])
    let cues = lines.enumerated().map { EditableSubtitleCue(startTime: Double($0) * 9, endTime: Double($0) * 9 + 4, text: $1.0) }
    project.subtitleTracks = [EditableSubtitleTrack(name: "자막", language: "ko", cues: cues)]
    editor.project = project
    let started = Date.now
    chat.draft = "숫자나 장소를 말할 때 글자 대신 그림으로 보여줘"
    chat.submit(editor, app: app)
    while chat.busy { try await Task.sleep(for: .milliseconds(50)) }
    print("== \(String(format: "%.1f", -started.timeIntervalSinceNow))초 ·", chat.messages.last?.text.replacingOccurrences(of: "\n", with: " / ") ?? "")
    let made = editor.project.graphicLayers
    check(!made.isEmpty && made.allSatisfy(\.kind.isPicture), "채팅으로 그림 \(made.count)개")
    var right = 0
    for (cue, line) in zip(cues, lines) {
      let g = made.first { $0.start >= cue.startTime && $0.start < cue.endTime + 0.01 }
      let values = (g?.figures ?? []).map(\.value)
      let ok = line.1.contains(g?.kind)
      if ok { right += 1 }
      print(ok ? "  맞음" : "  다름", cue.text, "→", g.map { PictureProposal(.graphic($0)).title } ?? "없음")
      if !values.allSatisfy(line.2.contains) { check(false, "대사에 없는 값 \(values)") }
      if g?.kind == .bars, let f = g?.figures { check(f.allSatisfy { cue.text.contains($0.label) || ["이전", "이후"].contains($0.label) }, "이름표가 대사에 있음") }
    }
    check(right >= lines.count - 1, "어울리는 그림 \(right)/\(lines.count)")
    editor.undo()
    check(editor.project.graphicLayers.isEmpty, "한 번에 되돌리기")

    // 3) 버튼: 넣기, 취소, 그사이 편집이 바뀐 때.
    editor.directPictures(appModel: app)
    while editor.pictureTask != nil { try await Task.sleep(for: .milliseconds(20)) }
    check(editor.project.graphicLayers.count == made.count, "버튼으로 넣기 · \(editor.pictureStatus)")
    editor.undo()
    editor.directPictures(appModel: app)
    editor.pictureTask?.cancel()
    while editor.pictureTask != nil { try await Task.sleep(for: .milliseconds(20)) }
    check(editor.project.graphicLayers.isEmpty && editor.pictureStatus.contains("취소"), "취소하면 그대로")
    editor.directPictures(appModel: app)
    editor.project.subtitleTracks[0].cues[0].text = "바뀐 자막"
    while editor.pictureTask != nil { try await Task.sleep(for: .milliseconds(20)) }
    check(editor.project.graphicLayers.isEmpty && editor.pictureStatus.contains("그사이"), "바뀐 편집에는 넣지 않음")
    print(failures == 0 ? "PASS" : "FAILED \(failures)")
    exit(failures == 0 ? 0 : 1)
  }
}
