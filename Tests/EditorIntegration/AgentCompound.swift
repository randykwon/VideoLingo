import VideoLingoCore

@testable import VAutoLang

/// 여러 분야(컷·자막·화면·소리)가 한 문장에 섞인 요청 30개. 총괄·하위 에이전트 구조를 지금 구조와 견주는 기준입니다.
/// 한 가지라도 빠지거나 하지 말라는 일을 하면 틀린 것입니다. 이 문장에 맞춰 규칙을 만들지 마세요(docs/edit-agent-orchestration-ko.md).
extension AgentRequests {
  static func music(_ r: R, _ volume: Double) -> Bool { near(r.done.bgmTrack?.volume ?? 9, volume, 0.02) && r.done.bgmTrack?.isMuted == false }
  static func quieter(_ r: R) -> Bool { (r.done.bgmTrack?.volume ?? 9) < 0.38 }
  static func ink(_ r: R, _ ink: GraphicInk) -> Bool { style(r.done).textColorHex == ink.hex }
  static func gray(_ r: R) -> Bool { near(r.done.colorEffect.saturation, 0, 0.05) || r.done.colorEffect.advanced?.lutPreset == .monoNoir }
  static func sound(_ r: R, _ time: Double, _ gap: Double = 0.8) -> Bool { r.done.audioTracks.contains { near($0.timelineStart, time, gap) } }
  static func bigger(_ r: R) -> Bool { style(r.done).fontSize > style(r.before).fontSize }
  static func smaller(_ r: R) -> Bool { style(r.done).fontSize < style(r.before).fontSize }

  static let compound: [Ask] = [
    // 세 분야
    .init(group: "세 분야", text: "처음 5초 잘라내고, 맛있다고 할 때 하트 스티커 붙이고, 음악은 반으로 줄여줘") { long($0, 55) && sticker($0, "❤️", 15) && music($0, 0.2) },
    .init(group: "세 분야", text: "화면은 세로로 바꾸고 자막은 노란색으로 하고 음악은 20%로 맞춰줘") { $0.done.aspectPreset == .shortForm9x16 && ink($0, .yellow) && music($0, 0.2) && long($0, 60) },
    .init(group: "세 분야", text: "40초부터 45초까지 지우고 자막은 위쪽으로 올리고 잡음도 없애줘") { long($0, 55) && style($0.done).positionY < 0.4 && $0.done.exportOptions.voiceEnhancement.enableNoiseReduction },
    .init(group: "세 분야", text: "바다 장면은 어둡게 하고 그때 우쉬 소리 넣고 자막은 조금 크게 해줘") { r in layer(r, 30) { $0.brightness < 0 } && r.done.colorEffect.isIdentity && sound(r, 30) && bigger(r) },
    .init(group: "세 분야", text: "15초에 ‘시장 구경’ 자막 넣고 딩동 소리도 넣고 전체를 조금 밝게 해줘") { r in lines(r.done).contains { $0.text == "시장 구경" && near($0.startTime, 15) } && sound(r, 15) && r.done.colorEffect.brightness > 0 },
    .init(group: "세 분야", text: "마지막 10초 잘라내고 음악은 끝에서 서서히 작아지게 하고 화면은 정사각형으로 해줘") { long($0, 50) && ($0.done.bgmTrack?.fadeOutDuration ?? 0) > max(0.5, $0.before.bgmTrack?.fadeOutDuration ?? 0) && $0.done.aspectPreset == .square1x1 },
    .init(group: "세 분야", text: "세로 화면으로 만들고 앞 10초 빼고 자막 글씨 키워줘") { $0.done.aspectPreset == .shortForm9x16 && long($0, 50) && near($0.done.clips[0].sourceStart, 10) && bigger($0) },
    .init(group: "세 분야", text: "구독 자막 지우고 52초에 좋아요 스티커 붙이고 음악은 꺼줘") { r in !texts(r).contains { $0.contains("구독") } && texts(r).count == 5 && sticker(r, "👍", 52) && (r.done.bgmTrack == nil || r.done.bgmTrack?.isMuted == true || r.done.bgmTrack?.volume == 0) && long(r, 60) },
    .init(group: "세 분야", text: "바람 부는 장면은 절반 속도로 하고 자막은 파란색으로 하고 배경음악은 조금 줄여줘") { r in spots(r).contains { near($0.start, 42, 1.5) && near($0.rate, 0.5, 0.05) } && ink(r, .blue) && quieter(r) },
    // 앞에서 길이가 바뀌면 뒤 시각도 밀려야 합니다: 30초 → 27.5초
    .init(group: "세 분야", text: "20초부터 25초까지 두 배 빠르게 하고 30초에 ‘바다로!’ 제목 띄우고 우쉬 효과음도 넣어줘") { r in long(r, 57.5) && r.done.graphicLayers.contains { $0.text.contains("바다로!") && near($0.start, 27.5) } && sound(r, 27.5) },
    // 하지 말라는 일
    .init(group: "금지", text: "영상은 자르지 말고 자막만 굵게 하고 음악은 절반으로 줄여줘") { long($0, 60) && $0.done.clips.count == 1 && style($0.done).isBold && music($0, 0.2) },
    .init(group: "금지", text: "색은 건드리지 말고 앞 5초 자르고 세로로 바꿔줘") { plain($0.done) && long($0, 55) && $0.done.aspectPreset == .shortForm9x16 },
    .init(group: "금지", text: "음악은 그대로 두고 원본 소리만 반으로 줄이고 자막은 빨간색으로 바꿔줘") { music($0, 0.4) && near($0.done.clips[0].volume, 0.5, 0.05) && ink($0, .red) },
    .init(group: "금지", text: "자막은 손대지 말고 10초에서 20초까지 잘라내고 흑백으로 해줘") { long($0, 50) && gray($0) && style($0.done) == style($0.before) },
    .init(group: "금지", text: "스티커는 넣지 말고 맛있다고 할 때 딩동 소리만 넣고 화면은 조금 밝게 해줘") { $0.done.trackedAttachments.isEmpty && sound($0, 20) && $0.done.colorEffect.brightness > 0 },
    .init(group: "금지", text: "길이는 그대로 두고 시장 장면만 따뜻하게 하고 배경음악은 키워줘") { r in long(r, 60) && layer(r, 10) { ($0.warmth ?? 0) > 0 } && r.done.colorEffect.isIdentity && (r.done.bgmTrack?.volume ?? 0) > 0.45 },
    .init(group: "금지", text: "전환은 넣지 말고 첫 번째 클립 지우고 나머지는 1.5배속으로 해줘", clips: true) { r in long(r, 33.3, 0.6) && r.done.clips.allSatisfy { $0.transitionIn.type == .none } },
    .init(group: "금지", text: "두 번째 클립은 건드리지 말고 세 번째 클립만 두 배 빠르게 하고 음악은 20%로 해줘", clips: true) { rates($0).map { ($0 * 10).rounded() / 10 } == [1, 1, 2] && music($0, 0.2) },
    // 영상 근거(민지 34~38초, BLUE HARBOR 36초, 빨간 우산 32~40초)
    .init(group: "근거", text: "민지가 나오는 부분만 남기고 자막은 노란색으로 하고 음악은 반으로 줄여줘. 색감은 건드리지 마.") { long($0, 4, 1) && near($0.done.clips[0].sourceStart, 34) && ink($0, .yellow) && music($0, 0.2) && plain($0.done) },
    .init(group: "근거", text: "빨간 우산이 보이는 장면에 ‘등대 도착’ 자막 넣고 그 장면만 밝게 해줘") { r in lines(r.done).contains { $0.text == "등대 도착" && (31...40).contains($0.startTime) } && layer(r, 32) { $0.brightness > 0 } && r.done.colorEffect.isIdentity },
    .init(group: "근거", text: "화면에 BLUE HARBOR가 보일 때 좋아요 스티커 붙이고 음악은 줄여줘") { sticker($0, "👍", 36) && quieter($0) },
    .init(group: "근거", text: "민지가 나올 때 하트 스티커 붙이고 화면은 세로로 바꿔줘") { sticker($0, "❤️", 34) && $0.done.aspectPreset == .shortForm9x16 },
    // 클립 번호
    .init(group: "클립", text: "마지막 클립을 맨 앞으로 옮기고 클립 사이에 디졸브 넣고 자막은 숨겨줘", clips: true) { r in near(r.done.clips[0].sourceStart, 30) && r.done.clips.dropFirst().allSatisfy { $0.transitionIn.type == .crossDissolve } && !r.done.subtitleTracks[0].isVisible },
    .init(group: "클립", text: "두 번째 클립 흔들림 잡고 세 번째 클립은 거꾸로 재생해줘", clips: true) { $0.done.clips.map { $0.stabilization?.isEnabled ?? false } == [false, true, false] && $0.done.clips.map(\.isReversed) == [false, false, true] },
    .init(group: "클립", text: "첫 번째 클립 지우고 전체 흑백으로 하고 4K로 설정해줘", clips: true) { long($0, 50) && near($0.done.clips[0].sourceStart, 10) && gray($0) && $0.done.resolutionPreset == .p2160 },
    .init(group: "클립", text: "두 번째 클립만 밝게 하고 음악은 꺼주고 자막은 조금 작게 해줘", clips: true) { r in r.done.colorEffect.isIdentity && r.done.colorLayers.count == 1 && layer(r, 10) { $0.brightness > 0 } && (r.done.bgmTrack == nil || r.done.bgmTrack?.isMuted == true || r.done.bgmTrack?.volume == 0) && smaller(r) },
    // 네 가지 이상, 또는 서로 얽힌 일
    .init(group: "많음", text: "앞 5초 자르고, 자막은 노란색으로 굵게, 음악은 반으로, 화면은 세로로 해줘") { long($0, 55) && ink($0, .yellow) && style($0.done).isBold && music($0, 0.2) && $0.done.aspectPreset == .shortForm9x16 },
    .init(group: "많음", text: "맛있다는 장면에서 화면 2초 멈추고 하트 스티커 붙이고 딩동 소리도 넣어줘") { long($0, 62) && sticker($0, "❤️", 20, 2.5) && sound($0, 20, 2.5) },
    .init(group: "많음", text: "모든 자막을 영어로 번역하고 글씨는 조금 작게 하고 음악은 30%로 맞춰줘") { r in texts(r).count == 6 && texts(r).allSatisfy(latin) && smaller(r) && music(r, 0.3) },
    .init(group: "많음", text: "흑돼지를 흑우로 바꾸고 그 장면은 천천히 보여주고 음악은 조금 줄여줘") { r in texts(r).contains { $0.contains("흑우") } && !texts(r).contains { $0.contains("흑돼지") } && spots(r).contains { near($0.start, 10, 1.5) && $0.rate < 1 } && quieter(r) },
  ]
}
