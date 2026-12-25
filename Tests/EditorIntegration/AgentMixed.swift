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
    .init(group: "새 복합", text: "첫 번째 클립은 두 배 빠르게 하고 세 번째 클립만 어둡게 하고 자막은 숨겨줘", clips: true) { r in rates(r).first == 2 && long(r, 55) && r.done.colorEffect.isIdentity && r.done.colorLayers.count == 1 && layer(r, 30) { $0.brightness < 0 } && !r.done.subtitleTracks[0].isVisible },
    .init(group: "새 복합", text: "모든 자막을 존댓말 대신 반말로 바꾸고 음악은 절반으로 줄이고 가로 화면으로 해줘") { r in texts(r).count == 6 && texts(r) != lines(r.before).map(\.text) && music(r, 0.2) && r.done.aspectPreset == .landscape16x9 },
    .init(group: "새 복합", text: "민지가 나올 때 불꽃 스티커 붙이고 음악은 줄이고 자막은 노란색으로 해줘") { sticker($0, "🔥", 34) && quieter($0) && ink($0, .yellow) },
    .init(group: "새 복합", text: "클립 사이마다 디졸브 넣고 두 번째 클립 빼고 음악은 꺼줘", clips: true) { r in long(r, 40, 1.2) && (r.done.bgmTrack == nil || r.done.bgmTrack?.isMuted == true || r.done.bgmTrack?.volume == 0) },
    .init(group: "새 복합", text: "지나가는 사람들을 화면에서 지우고 음악은 반으로 줄여줘") { $0.after == $0.before || same($0) },
  ]
}
