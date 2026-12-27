import AppKit
import VideoLingoCore

@testable import VAutoLang

/// 진짜 모델로 "긴 자막 나눠줘"를 채팅에 보내 확인합니다: 글이 그대로인지, 줄이 넘치지 않는지, 뜻이 깨지는 자리가 없는지, 말한 때에 맞는지.
/// 사용법: agent-requests.sh처럼 켠 서버 주소를 인자로 줍니다.
@main struct CaptionSplit {
  static let korean = [
    "오늘 저희 프로그램에서는 인공지능이 방송 편집을 어떻게 바꾸고 있는지 현장의 목소리를 직접 들어 보겠습니다",
    "비가 많이 와서 밖에 나갈 수 없었지만 우리는 창가에 앉아 따뜻한 커피를 마시면서 이야기를 나눴습니다",
    "이 제품은 한 번 충전하면 최대 30 시간 동안 사용할 수 있고 방수 기능도 갖추고 있습니다",
    "저는 원래 회사에서 디자이너로 일하다가 삼 년 전에 이 가게를 시작하게 되었는데 처음에는 손님이 하루에 두 명밖에 없었어요",
    "그러니까 제가 말하고 싶은 건 돈이 중요한 게 아니라 우리가 함께 보낸 시간이 더 소중하다는 거예요",
    "김민수 교수는 지난 2024년 3월 서울대학교에서 열린 학술대회에서 새로운 연구 결과를 발표했습니다",
    "먼저 양파를 잘게 썰고 팬에 기름을 두른 다음 약한 불에서 십 분 정도 천천히 볶아 주세요",
    "짧은 자막은 그대로",
    "어제 친구가 추천해 준 식당에 갔는데 줄이 너무 길어서 한 시간이나 기다렸지만 정말 맛있어서 다시 가고 싶어요",
    "이번 업데이트에서는 여러분이 가장 많이 요청하신 다크 모드와 자동 저장 기능을 새로 추가했습니다",
    "아이들이 안전하게 놀 수 있는 공간을 만들기 위해 주민들이 직접 나서서 골목길을 청소하고 벽화를 그렸습니다",
    "솔직히 말하면 처음 봤을 때는 별로 기대하지 않았는데 써 보니까 생각보다 훨씬 편하고 가격도 괜찮더라고요",
  ]
  static let english = [
    "We decided to stay at the hotel because the weather was terrible and the road to the beach was closed until the next morning",
    "If you want to get better at cooking you should start with simple recipes that only need a few ingredients and practice them every week",
    "The company announced that it will open a new research center in Seoul next year and hire more than two hundred engineers",
  ]

  @MainActor static func main() async throws {
    setvbuf(stdout, nil, _IOLBF, 0)
    _ = NSApplication.shared
    let app = AppModel(autoloadLastVideo: false)
    let editor = app.editor
    editor.aiEditPreference.mode = .customEndpoint
    editor.aiEditPreference.customEndpoint = CommandLine.arguments[1]
    editor.aiEditPreference.customModel = "local"
    let chat = editor.editChat
    chat.speakReplies = false; chat.proactive = false; chat.autoApply = true
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print(ok ? "OK" : "FAIL", what); if !ok { failures += 1 } }

    for (language, texts, limit, badStart, badEnd) in [
      ("ko", korean, 16, "^(?:수 |수$|것|건 |게 |있습니다|있고|있는|없었지만|싶|주세요|보겠습니다|시간|번 |명|동안|거예요|준 )", "(?:^| )(?:이|한|두|최대|따뜻한|새로운|30|2024년|더|가장|훨씬)$"),
      ("en", english, 42, "^$", "(?i)\\b(?:the|a|an|to|of|at|in|that|and|because|will|should|more|than|two|if|you)$"),
    ] {
      var cues: [EditableSubtitleCue] = [], t = 0.0
      for text in texts {
        var words: [SpokenWord] = []
        let start = t
        for (i, w) in text.split(separator: " ").enumerated() {
          if i % 5 == 4 { t += 0.35 }
          words.append(.init(String(w), t, t + 0.42)); t += 0.42
        }
        cues.append(EditableSubtitleCue(startTime: start, endTime: t, text: text).speaking(words))
        t += 0.5
      }
      var project = VideoEditProject(clips: [.init(sourcePath: "/nonexistent.mp4", sourceDuration: t + 1)])
      project.subtitleTracks = [EditableSubtitleTrack(name: "자막", language: language, cues: cues)]
      editor.project = project
      let started = Date.now
      chat.draft = "긴 자막을 의미 단위로 나눠줘"
      chat.submit(editor, app: app)
      while chat.busy { try await Task.sleep(for: .milliseconds(50)) }
      print("== \(language) \(String(format: "%.1f", -started.timeIntervalSinceNow))초 ·", chat.messages.last?.text.replacingOccurrences(of: "\n", with: " / ") ?? "")
      let made = editor.project.subtitleTracks[0].cues
      for cue in made { print(String(format: "  %6.2f–%6.2f  ", cue.startTime, cue.endTime) + cue.text.replacingOccurrences(of: "\n", with: " / ")) }
      func bare(_ list: [EditableSubtitleCue]) -> String { list.map(\.text).joined().filter { !$0.isWhitespace } }
      check(bare(made) == bare(cues), "\(language): 글이 그대로")
      let lines = made.flatMap { $0.text.split(separator: "\n").map(String.init) }
      check(lines.allSatisfy { $0.count <= limit } && made.allSatisfy { $0.text.split(separator: "\n").count <= 2 }, "\(language): 줄 길이와 줄 수")
      let bad = lines.filter { line in
        line.range(of: badStart, options: .regularExpression) != nil || line.range(of: badEnd, options: .regularExpression) != nil
      }
      check(bad.isEmpty, "\(language): 뜻이 깨지는 자리 \(bad)")
      // 나뉜 자막의 시작은 그 첫 낱말을 말한 때여야 합니다.
      let words = cues.flatMap { $0.spokenWords ?? [] }
      let late = made.filter { cue in
        let first = cue.text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        return !words.contains { $0.text == first && abs($0.start - cue.startTime) < 0.02 }
      }
      check(late.isEmpty, "\(language): 말한 때에 시작 (어긋남 \(late.count)개)")
    }
    print(failures == 0 ? "PASS" : "FAILED \(failures)")
    exit(failures == 0 ? 0 : 1)
  }
}
