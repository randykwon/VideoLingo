import VideoLingoCore

@testable import VAutoLang

/// 여러 분야가 섞인 요청 12개. 복합 30문장의 결과를 보고 고친 뒤, 처음 보는 문장에서도 나아졌는지 확인하려고 고치기 전에 만들었습니다.
/// 이 문장에 맞춰 규칙을 만들지 마세요.
extension AgentRequests {
  static let mixed: [Ask] = [
    .init(group: "새 복합", text: "맨 앞 4초 지우고 자막은 분홍색으로 바꾸고 배경음악은 30%로 낮춰줘") { long($0, 56) && ink($0, .pink) && music($0, 0.12) || long($0, 56) && ink($0, .pink) && music($0, 0.3) },
    .init(group: "새 복합", text: "바람 분다고 할 때 불꽃 스티커 넣고 자막은 아래로 내리고 원본 소리는 꺼줘") { sticker($0, "🔥", 42) && $0.done.clips.allSatisfy(\.isMuted) && $0.done.bgmTrack?.isMuted == false && long($0, 60) },
    .init(group: "새 복합", text: "전체를 1.2배속으로 하고 색은 차갑게, 음악은 조금 키워줘") { long($0, 50) && ($0.done.colorEffect.warmth) < 0 && ($0.done.bgmTrack?.volume ?? 0) > 0.42 },
    .init(group: "새 복합", text: "25초에 셔터 소리 넣고 그때 화면 1초 멈추고 자막은 작게 해줘") { r in long(r, 61) && r.done.audioTracks.count == 1 && smaller(r) },
    .init(group: "새 복합", text: "50초부터 끝까지 잘라내고 화면은 정사각형으로 바꾸고 말소리 잡음 줄여줘") { long($0, 50) && $0.done.aspectPreset == .square1x1 && $0.done.exportOptions.voiceEnhancement.enableNoiseReduction },
    .init(group: "새 복합", text: "음악은 건드리지 말고 흑돼지 자막 지우고 전체적으로 밝게 해줘") { r in music(r, 0.4) && texts(r).count == 5 && !texts(r).contains { $0.contains("흑돼지") } && r.done.colorEffect.brightness > 0 && long(r, 60) },
    .init(group: "새 복합", text: "속도는 그대로 두고 35초에 박수 스티커 붙이고 음악은 끝에서 천천히 사라지게 해줘") { long($0, 60) && sticker($0, "👏", 35) && ($0.done.bgmTrack?.fadeOutDuration ?? 0) > max(0.5, $0.before.bgmTrack?.fadeOutDuration ?? 0) },
    .init(group: "새 복합", text: "첫 번째 클립은 두 배 빠르게 하고 세 번째 클립만 어둡게 하고 자막은 숨겨줘", clips: true) { r in rates(r).first == 2 && long(r, 55) && r.done.colorEffect.isIdentity && r.done.colorLayers.count == 1 && layer(r, 25) { $0.brightness < 0 } && !r.done.subtitleTracks[0].isVisible },
    .init(group: "새 복합", text: "모든 자막을 존댓말 대신 반말로 바꾸고 음악은 절반으로 줄이고 가로 화면으로 해줘") { r in texts(r).count == 6 && texts(r) != lines(r.before).map(\.text) && music(r, 0.2) && r.done.aspectPreset == .landscape16x9 },
    .init(group: "근거", text: "민지가 나올 때 불꽃 스티커 붙이고 음악은 줄이고 자막은 노란색으로 해줘") { sticker($0, "🔥", 34) && quieter($0) && ink($0, .yellow) },
    .init(group: "새 복합", text: "클립 사이마다 디졸브 넣고 두 번째 클립 빼고 음악은 꺼줘", clips: true) { r in long(r, 40, 1.2) && (r.done.bgmTrack == nil || r.done.bgmTrack?.isMuted == true || r.done.bgmTrack?.volume == 0) },
    .init(group: "새 복합", text: "지나가는 사람들을 화면에서 지우고 음악은 반으로 줄여줘") { $0.after == $0.before || same($0) },
  ]

  /// 위 12문장의 결과를 보고 고치기 전에 쓴 두 번째 묶음.
  static let mixed2: [Ask] = [
    .init(group: "새 복합2", text: "끝에 8초 날리고 자막은 보라색으로, 음악은 15%로 해줘") { long($0, 52) && ink($0, .purple) && music($0, 0.15) },
    .init(group: "새 복합2", text: "8초에 비프 소리 넣고 48초에 불꽃 스티커 붙이고 자막은 위로 올려줘") { sound($0, 8) && sticker($0, "🔥", 48) && style($0.done).positionY < style($0.before).positionY },
    .init(group: "새 복합2", text: "화면은 가로로 하고 말소리 울림 없애고 음악은 조금 줄여줘") { $0.done.aspectPreset == .landscape16x9 && $0.done.exportOptions.voiceEnhancement != $0.before.exportOptions.voiceEnhancement && quieter($0) && long($0, 60) },
    .init(group: "새 복합2", text: "자막은 그대로 두고 25초부터 35초까지 빼고 전체를 흑백으로 해줘") { long($0, 50) && gray($0) && style($0.done) == style($0.before) },
    .init(group: "새 복합2", text: "시장 장면은 두 배 빠르게 하고 그 장면에 하트 스티커 붙이고 음악은 꺼줘") { r in r.done.totalDuration < 59.5 && r.done.totalDuration > 58 && sticker(r, "❤️", 10) && (r.done.bgmTrack == nil || r.done.bgmTrack?.isMuted == true || r.done.bgmTrack?.volume == 0) },
    .init(group: "새 복합2", text: "두 번째 클립 지우고 자막은 굵은 파란색으로 하고 음악은 키워줘", clips: true) { long($0, 40) && ink($0, .blue) && ($0.done.bgmTrack?.volume ?? 0) > 0.42 },
    .init(group: "새 복합2", text: "첫 번째 클립만 흑백으로 하고 마지막 클립은 1.5배속으로 하고 자막은 크게 해줘", clips: true) { r in long(r, 50) && layer(r, 0) { $0.saturation < 0.1 } && bigger(r) },
    .init(group: "새 복합2", text: "맛있다고 할 때 화면 1초 멈추고 음악은 그대로 두고 자막은 노란색으로 바꿔줘") { long($0, 61) && ink($0, .yellow) && music($0, 0.4) },
    .init(group: "새 복합2", text: "영상 앞 3초랑 마지막 5초 자르고 세로로 바꾸고 원본 소리는 절반으로 줄여줘") { long($0, 52) && $0.done.aspectPreset == .shortForm9x16 && $0.done.clips.allSatisfy { near($0.volume, 0.5, 0.02) } },
    .init(group: "근거", text: "빨간 우산 나오는 장면에 하트 스티커 붙이고 그 장면은 천천히 보여주고 자막은 작게 해줘") { sticker($0, "❤️", 32) && $0.done.totalDuration > 63 && smaller($0) },
    .init(group: "새 복합2", text: "모든 자막을 일본어로 번역하고 노란색으로 하고 화면은 조금 밝게 해줘") { r in texts(r).count == 6 && !texts(r).contains { $0.contains { ("가"..."힣").contains($0) } } && ink(r, .yellow) && r.done.colorEffect.brightness > 0 },
    .init(group: "새 복합2", text: "배경에 있는 자동차를 지우고 자막은 노란색으로 해줘") { same($0) },
  ]

  /// 앞의 두 묶음 결과를 보고 고치기 전에 쓴 세 번째 묶음.
  static let mixed3: [Ask] = [
    .init(group: "새 복합3", text: "12초부터 18초까지 삭제하고 자막은 파란색으로 하고 배경음악은 두 배로 키워줘") { long($0, 54) && ink($0, .blue) && music($0, 0.8) },
    .init(group: "새 복합3", text: "바다로 간다고 할 때 우쉬 효과음 넣고 화면은 세로로 하고 자막은 숨겨줘") { sound($0, 30) && $0.done.aspectPreset == .shortForm9x16 && !$0.done.subtitleTracks[0].isVisible },
    .init(group: "새 복합3", text: "전체를 0.8배속으로 하고 자막은 크게 하고 음악은 처음에 서서히 커지게 해줘") { long($0, 75, 1) && bigger($0) && ($0.done.bgmTrack?.fadeInDuration ?? 0) > max(0.5, $0.before.bgmTrack?.fadeInDuration ?? 0) },
    .init(group: "새 복합3", text: "마지막 클립 빼고 전체를 따뜻하게 하고 자막은 빨간색으로 해줘", clips: true) { long($0, 30) && $0.done.colorEffect.warmth > 0 && ink($0, .red) },
    .init(group: "새 복합3", text: "5초에 ‘출발’ 자막 넣고 5초에 뿅 소리도 넣고 색은 차갑게 해줘") { r in texts(r).contains("출발") && sound(r, 5) && r.done.colorEffect.warmth < 0 },
    .init(group: "새 복합3", text: "자르는 건 하지 말고 바람 부는 장면만 어둡게 하고 음악은 10%로 해줘") { long($0, 60) && $0.done.colorEffect.isIdentity && layer($0, 42) { $0.brightness < 0 } && music($0, 0.1) },
    .init(group: "새 복합3", text: "첫 번째 클립이랑 두 번째 클립 순서 바꾸고 자막은 작게 하고 음악은 줄여줘", clips: true) { r in smaller(r) && quieter(r) && near(r.done.clips.first?.sourceStart ?? 0, 10) && long(r, 60) },
    .init(group: "새 복합3", text: "흑돼지 자막을 ‘시장 맛집’으로 바꾸고 20초에 폭죽 스티커 넣고 원본 소리 조금 줄여줘") { r in texts(r).contains("시장 맛집") && r.done.trackedAttachments.contains { near($0.startTime, 20) } && r.done.clips.allSatisfy { $0.volume < 0.95 } },
    .init(group: "근거", text: "민지 나오는 데만 어둡게 하고 자막은 위로 올리고 음악은 절반으로 해줘") { layer($0, 34) { $0.brightness < 0 } && $0.done.colorEffect.isIdentity && style($0.done).positionY < style($0.before).positionY && music($0, 0.2) },
    .init(group: "새 복합3", text: "40초부터 끝까지 두 배 빠르게 하고 화면은 정사각형으로 하고 색감은 흑백으로 해줘") { long($0, 50) && $0.done.aspectPreset == .square1x1 && gray($0) },
    .init(group: "새 복합3", text: "음악 끄고 울리는 소리 잡아주고 자막은 가운데로 옮겨줘") { r in (r.done.bgmTrack == nil || r.done.bgmTrack?.isMuted == true || r.done.bgmTrack?.volume == 0) && r.done.exportOptions.voiceEnhancement != r.before.exportOptions.voiceEnhancement && near(style(r.done).positionY, 0.5, 0.05) },
    .init(group: "새 복합3", text: "내 목소리를 영어 성우 목소리로 바꾸고 화면은 밝게 해줘") { same($0) },
  ]
}
