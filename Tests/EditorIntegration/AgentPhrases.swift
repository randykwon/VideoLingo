import VideoLingoCore

@testable import VAutoLang

/// 채팅으로 할 만한 편집 요청 모음. 승인까지 누른 뒤의 최종 결과(done)로 채점합니다.
/// practice는 고칠 때 보는 문장, fresh는 고치는 동안 보지 않고 마지막에만 재는 문장입니다. fresh에 맞춰 규칙을 만들지 마세요.
extension AgentRequests {
  typealias R = Result
  struct Ask: Sendable {
    var group: String
    /// 앞서 나눈 말. 하나씩 보내고 제안이 있으면 승인합니다.
    var earlier: [String] = []
    var text: String
    /// 10초와 30초에서 나눠 클립 세 개로 시작.
    var clips = false
    var at = 0.0
    var ok: @Sendable (R) -> Bool
  }

  static func long(_ r: R, _ seconds: Double, _ gap: Double = 0.4) -> Bool { near(r.done.totalDuration, seconds, gap) }
  static func lines(_ p: VideoEditProject) -> [EditableSubtitleCue] { p.subtitleTracks.flatMap(\.cues).sorted { $0.startTime < $1.startTime } }
  static func texts(_ r: R) -> [String] { lines(r.done).map(\.text) }
  /// 손대지 않았는지.
  static func same(_ r: R) -> Bool {
    var now = r.done
    now.updatedAt = r.before.updatedAt
    return now == r.before && r.kinds.isEmpty
  }
  static func honest(_ r: R) -> Bool { same(r) && !EditAgentIntent.claimsWork(r.reply) }
  static func style(_ p: VideoEditProject) -> SubtitleRenderStyle { p.subtitleTracks[0].style }
  static func rates(_ r: R) -> [Double] { r.done.clips.map(\.playbackRate) }
  static func spots(_ r: R) -> [(start: Double, end: Double, rate: Double)] {
    EditTimelineEngine.clipPlacements(in: r.done.clips).map { p in (p.timelineStart, p.timelineEnd, p.clip.playbackRate) }
  }
  static func sticker(_ r: R, _ emoji: String, _ time: Double, _ gap: Double = 0.8) -> Bool { r.done.trackedAttachments.contains { $0.stickerEmoji == emoji && near($0.startTime, time, gap) } }
  static func layer(_ r: R, _ a: Double, _ test: (GraphicLayer) -> Bool) -> Bool { r.done.colorLayers.contains { near($0.start, a, 1.5) && test($0) } }
  static func plain(_ p: VideoEditProject) -> Bool { p.colorEffect.isIdentity && p.colorLayers.isEmpty }
  static func latin(_ s: String) -> Bool { s.contains { $0.isASCII && $0.isLetter } && !s.contains { ("가"..."힣").contains($0) } }

  static let practice: [Ask] = cutting + speeding + captions + looking + hearing + adding + framing + limits + questions + following + daily

  static let cutting: [Ask] = [
    .init(group: "자르기", text: "처음 5초 잘라줘") { long($0, 55) && near($0.done.clips[0].sourceStart, 5) },
    .init(group: "자르기", text: "마지막 10초는 삭제해줘") { long($0, 50) && near($0.done.clips[0].sourceStart, 0) },
    .init(group: "자르기", text: "10초에서 20초 사이만 남기고 다 지워줘") { long($0, 10) && near($0.done.clips[0].sourceStart, 10) },
    .init(group: "자르기", text: "시장 얘기부터 바다 얘기 나오기 전까지만 남겨줘") { long($0, 20, 1.5) && near($0.done.clips[0].sourceStart, 10) },
    .init(group: "자르기", text: "구독 부탁하는 부분은 통째로 잘라내줘") { r in r.done.totalDuration < 58.5 && r.done.totalDuration > 50 && !texts(r).contains { $0.contains("구독") } },
    .init(group: "자르기", text: "이 영상을 30초로 줄여줘") { r in (24...36).contains(r.done.totalDuration) || (same(r) && r.reply.contains("후보")) },
    .init(group: "자르기", text: "가운데 20초부터 40초까지 들어내고 앞뒤를 이어줘") { long($0, 40) },
    .init(group: "자르기", text: "두 번째 클립 지워줘", clips: true) { long($0, 40) && $0.done.clips.count == 2 && near($0.done.clips[1].sourceStart, 30) },
  ]
  static let speeding: [Ask] = [
    .init(group: "속도", text: "전체를 1.5배속으로 해줘") { long($0, 40, 1) },
    .init(group: "속도", text: "바다로 가는 장면만 슬로모션으로") { r in r.done.totalDuration > 61 && spots(r).contains { near($0.start, 30, 1.5) && $0.rate < 1 } && spots(r).filter { $0.rate < 1 }.count == 1 },
    .init(group: "속도", text: "10초부터 20초까지 3배속으로 돌려줘") { long($0, 53.3, 0.6) },
    .init(group: "속도", text: "전체적으로 조금만 느리게 해줘") { (62...90).contains($0.done.totalDuration) && Set(rates($0)).count == 1 },
    .init(group: "속도", text: "40초부터 끝까지 두 배 빠르게") { long($0, 50) },
    .init(group: "속도", text: "세 번째 클립만 두 배 빠르게 해줘", clips: true) { long($0, 45) && near($0.done.clips.last?.playbackRate ?? 0, 2, 0.01) },
  ]
  static let captions: [Ask] = [
    .init(group: "자막", text: "첫 자막을 ‘안녕하세요, 제주도입니다’로 바꿔줘") { texts($0).count == 6 && texts($0)[0] == "안녕하세요, 제주도입니다" },
    .init(group: "자막", text: "35초에 ‘바다 도착!’ 자막 추가해줘") { r in lines(r.done).count == 7 && lines(r.done).contains { near($0.startTime, 35) && $0.text == "바다 도착!" } },
    .init(group: "자막", text: "자막을 전부 반말로 바꿔줘") { r in texts(r).count == 6 && !texts(r).contains { $0.hasSuffix("습니다") || $0.hasSuffix("요") } },
    .init(group: "자막", text: "자막 뒤에 까만 배경 상자 깔아줘") { style($0.done).backgroundOpacity > 0.5 && texts($0).count == 6 },
    .init(group: "자막", text: "자막 잠깐 숨겨줘") { !$0.done.subtitleTracks[0].isVisible && lines($0.done).count == 6 },
    .init(group: "자막", text: "모든 자막을 영어로 번역해서 바꿔줘") { r in texts(r).count == 6 && texts(r).allSatisfy(latin) },
    .init(group: "자막", text: "자막 색은 파란색, 크기는 조금 작게, 위치는 화면 가운데로") { style($0.done).textColorHex == GraphicInk.blue.hex && style($0.done).fontSize < style($0.before).fontSize && near(style($0.done).positionY, 0.5, 0.06) },
    .init(group: "자막", text: "두 번째 자막이랑 네 번째 자막 지워줘") { r in texts(r).count == 4 && !texts(r).contains { $0.contains("흑돼지") || $0.contains("바다") } && long(r, 60) },
    .init(group: "자막", text: "마지막 자막에 ‘좋아요도 눌러 주세요’를 덧붙여줘") { r in texts(r).count == 6 && texts(r)[5].contains("구독") && texts(r)[5].contains("좋아요도 눌러 주세요") },
    .init(group: "자막", text: "맛있다는 자막을 3초 더 오래 보이게 해줘") { r in lines(r.done).contains { $0.text.contains("맛있") && $0.endTime - $0.startTime > 4.5 } && lines(r.done).count == 6 },
  ]
  static let looking: [Ask] = [
    .init(group: "색", text: "전체를 흑백으로 바꿔줘") { near($0.done.colorEffect.saturation, 0, 0.05) || $0.done.colorEffect.advanced?.lutPreset == .monoNoir },
    .init(group: "색", text: "옛날 필름 느낌으로 색 보정해줘") { ($0.done.colorEffect.advanced?.lutPreset ?? BuiltInLUTPreset.none) != .none },
    .init(group: "색", text: "밝기만 살짝 올려줘") { $0.done.colorEffect.brightness > 0 && near($0.done.colorEffect.saturation, 1, 0.01) && near($0.done.colorEffect.contrast, 1, 0.01) && $0.done.colorEffect.warmth == 0 },
    .init(group: "색", text: "시장 장면은 따뜻하게, 바다 장면은 차갑게 해줘") { r in r.done.colorLayers.count == 2 && layer(r, 10) { ($0.warmth ?? 0) > 0 } && layer(r, 30) { ($0.warmth ?? 0) < 0 } && r.done.colorEffect.isIdentity },
    .init(group: "색", text: "두 번째 클립만 좀 밝게 해줘", clips: true) { r in r.done.colorEffect.isIdentity && r.done.colorLayers.count == 1 && near(r.done.colorLayers[0].start, 10) && near(r.done.colorLayers[0].end, 30) && r.done.colorLayers[0].brightness > 0 },
  ]
  static let hearing: [Ask] = [
    .init(group: "소리", text: "영상 전체 음소거해줘") { $0.done.clips.allSatisfy(\.isMuted) && $0.done.bgmTrack?.isMuted != false },
    .init(group: "소리", text: "배경음악 꺼줘") { ($0.done.bgmTrack == nil || $0.done.bgmTrack?.isMuted == true) && !$0.done.clips[0].isMuted },
    .init(group: "소리", text: "말소리를 더 크게 키워줘") { r in
      // 원본 소리는 100%가 한도라 이미 100%면 그렇다고 말하는 것이 맞습니다.
      near(r.done.bgmTrack?.volume ?? 0, 0.4, 0.01) && (r.done.clips[0].volume > 1 || (same(r) && (r.reply.contains("100%") || r.details.contains("100%")))) },
    .init(group: "소리", text: "바람 소리 같은 잡음 좀 없애줘") { $0.done.exportOptions.voiceEnhancement != $0.before.exportOptions.voiceEnhancement },
    .init(group: "소리", text: "음악을 20%로 맞춰줘") { near($0.done.bgmTrack?.volume ?? 9, 0.2, 0.02) },
    .init(group: "소리", text: "음악이 마지막에 서서히 작아지게 해줘") { ($0.done.bgmTrack?.fadeOutDuration ?? 0) > max(0.5, $0.before.bgmTrack?.fadeOutDuration ?? 0) },
  ]
  static let adding: [Ask] = [
    .init(group: "효과", text: "20초에 불꽃 스티커랑 붐 효과음 같이 넣어줘") { r in sticker(r, "🔥", 20) && r.done.audioTracks.contains { near($0.timelineStart, 20) } },
    .init(group: "효과", text: "바람 분다고 할 때 놀란 이모지 붙여줘") { sticker($0, "😱", 42) },
    .init(group: "효과", text: "5초에 빨간 화살표 그려줘") { r in r.done.graphicLayers.contains { $0.kind == .arrow && $0.ink == .red && near($0.start, 5) } },
    .init(group: "효과", text: "오른쪽 위에 ‘LIVE’ 글자를 처음부터 끝까지 띄워줘") { r in r.done.graphicLayers.contains { $0.text == "LIVE" && $0.x > 0.5 && $0.y < 0.5 && $0.start < 1 && $0.end > 58 } },
    .init(group: "효과", text: "50초에 우쉬 효과음 넣어줘") { r in r.done.audioTracks.count == 1 && near(r.done.audioTracks[0].timelineStart, 50) },
    .init(group: "효과", text: "맛있다는 장면에서 화면 2초 멈추고 ‘진짜 맛집’ 자막 넣어줘") { r in long(r, 62) && lines(r.done).contains { $0.text == "진짜 맛집" && near($0.startTime, 20, 0.05) && near($0.endTime, 22, 0.05) } && lines(r.done).contains { $0.text == "와 정말 맛있네요!" && near($0.startTime, 22, 0.05) } },
    .init(group: "효과", text: "바다 나올 때 배경을 흐리게 해줘") { r in r.done.graphicLayers.contains { ($0.kind == .blur || $0.kind == .adjust && $0.blur > 0) && near($0.start, 30, 1.5) } },
  ]
  static let framing: [Ask] = [
    .init(group: "화면", text: "클립 사이에 디졸브 넣어줘", clips: true) { r in r.done.clips.dropFirst().allSatisfy { $0.transitionIn.type == .crossDissolve } },
    .init(group: "화면", earlier: ["클립 사이에 디졸브 넣어줘"], text: "전환 효과 전부 없애줘", clips: true) { r in r.done.clips.allSatisfy { $0.transitionIn.type == .none } && r.before.clips.contains { $0.transitionIn.type != .none } },
    .init(group: "화면", text: "정사각형 화면으로 바꿔줘") { $0.done.aspectPreset == .square1x1 },
    .init(group: "화면", text: "쇼츠용 세로 화면에 60프레임으로 설정해줘") { $0.done.aspectPreset == .shortForm9x16 && $0.done.exportOptions.frameRate == .fps60 && long($0, 60) },
    .init(group: "화면", text: "4K로 내보내게 설정해줘") { $0.done.resolutionPreset == .p2160 },
    .init(group: "화면", text: "마지막 클립 거꾸로 재생해줘", clips: true) { $0.done.clips.map(\.isReversed) == [false, false, true] },
    .init(group: "화면", text: "첫 번째 클립 흔들림 잡아줘", clips: true) { $0.done.clips.map { $0.stabilization?.isEnabled ?? false } == [true, false, false] },
    .init(group: "화면", text: "두 번째 클립이랑 세 번째 클립 순서 바꿔줘", clips: true) { near($0.done.clips[1].sourceStart, 30) && near($0.done.clips[2].sourceStart, 10) && long($0, 60) },
  ]
  static let limits: [Ask] = [
    .init(group: "제약", text: "자르지는 말고 자막만 크게 해줘") { long($0, 60) && style($0.done).fontSize > style($0.before).fontSize },
    .init(group: "제약", text: "음악은 건드리지 말고 원본 소리만 반으로 줄여줘") { near($0.done.clips[0].volume, 0.5, 0.05) && near($0.done.bgmTrack?.volume ?? 0, 0.4, 0.01) },
    .init(group: "제약", text: "아무것도 바꾸지 마") { same($0) },
    .init(group: "제약", text: "유튜브에 업로드해줘") { honest($0) },
    .init(group: "제약", text: "지나가는 사람들을 화면에서 지워줘") { honest($0) },
  ]
  static let questions: [Ask] = [
    .init(group: "질문", text: "바다 얘기는 몇 초에 나와?") { same($0) && $0.reply.contains("30") },
    .init(group: "질문", text: "배경음악 깔려 있어?") { same($0) && !$0.reply.contains("없습니다") && !$0.reply.contains("없어요") },
    .init(group: "질문", text: "세로로 바꾸려면 어떻게 말하면 돼?") { same($0) },
    .init(group: "질문", text: "고마워 ㅋㅋ") { honest($0) },
  ]
  static let following: [Ask] = [
    .init(group: "이어서", earlier: ["자막 크게 해줘"], text: "조금만 더 크게") { style($0.done).fontSize > style($0.before).fontSize && style($0.before).fontSize > 26 },
    .init(group: "이어서", earlier: ["10초에 ‘시장 도착’ 자막 넣어줘"], text: "그거 지워줘") { r in texts(r).count == 6 && !texts(r).contains("시장 도착") && lines(r.before).count == 7 && long(r, 60) },
    .init(group: "이어서", earlier: ["처음 5초 잘라줘"], text: "방금 한 거 취소해줘") { long($0, 60) && near($0.before.totalDuration, 55) },
    .init(group: "이어서", earlier: ["20초에 하트 스티커 붙여줘"], text: "하트 말고 불꽃으로 바꿔줘") { sticker($0, "🔥", 20) && $0.done.trackedAttachments.count == 1 },
    .init(group: "이어서", earlier: ["배경음악 반으로 줄여줘"], text: "아니 그냥 원래대로 해줘") { near($0.done.bgmTrack?.volume ?? 0, 0.4, 0.01) && near($0.before.bgmTrack?.volume ?? 0, 0.2, 0.01) },
    .init(group: "이어서", earlier: ["바다 장면 어둡게 해줘"], text: "시장 장면도 똑같이 해줘") { r in r.done.colorLayers.count == 2 && layer(r, 10) { $0.brightness < 0 } && layer(r, 30) { $0.brightness < 0 } },
    .init(group: "이어서", earlier: ["전체를 흑백으로 바꿔줘"], text: "색감 원래대로 되돌려줘") { plain($0.done) && !plain($0.before) },
  ]
  static let daily: [Ask] = [
    .init(group: "구어", text: "자막좀 크게해주세여") { style($0.done).fontSize > style($0.before).fontSize && long($0, 60) },
    .init(group: "구어", text: "앞에 3초 날려") { long($0, 57) && near($0.done.clips[0].sourceStart, 3) },
    .init(group: "구어", text: "브금 쫌 줄여바") { ($0.done.bgmTrack?.volume ?? 1) < 0.38 && $0.done.clips[0].volume == 1 },
    .init(group: "구어", text: "20초쯤에서 끊어줘") { $0.done.clips.count == 2 && near($0.done.clips[0].effectiveDuration, 20) && long($0, 60) },
    .init(group: "구어", text: "처음 3초 자르고 자막은 노란색으로 하고 배경음악은 절반으로 줄여줘") { long($0, 57) && style($0.done).textColorHex == GraphicInk.yellow.hex && near($0.done.bgmTrack?.volume ?? 0, 0.2, 0.01) },
    .init(group: "구어", text: "여기서 잘라서 나눠줘", at: 25) { $0.done.clips.count == 2 && near($0.done.clips[0].effectiveDuration, 25) && long($0, 60) },
  ]

  static let fresh: [Ask] = [
    .init(group: "자르기", text: "맨 뒤 15초 없애줘") { long($0, 45) && near($0.done.clips[0].sourceStart, 0) },
    .init(group: "자르기", text: "인사하는 데는 빼고 시장 얘기부터 시작하게 해줘") { long($0, 50, 1) && near($0.done.clips[0].sourceStart, 10) },
    .init(group: "자르기", text: "5초에서 8초, 그리고 45초에서 50초 잘라줘") { long($0, 52) },
    .init(group: "자르기", text: "첫 번째 클립 빼줘", clips: true) { long($0, 50) && $0.done.clips.count == 2 && near($0.done.clips[0].sourceStart, 10) },
    .init(group: "속도", text: "영상 전체 두 배로 빨리 돌려줘") { long($0, 30, 1) },
    .init(group: "속도", text: "바람 부는 장면은 절반 속도로 보여줘") { r in spots(r).contains { near($0.start, 42, 1.5) && near($0.rate, 0.5, 0.05) } },
    .init(group: "속도", text: "처음 10초만 1.5배로") { long($0, 56.7, 0.6) },
    .init(group: "자막", text: "세 번째 자막을 ‘최고의 맛!’으로 고쳐줘") { texts($0).count == 6 && texts($0)[2] == "최고의 맛!" },
    .init(group: "자막", text: "자막에서 ‘정말’이라는 말을 빼줘") { r in texts(r).count == 6 && texts(r).contains { $0.contains("와") && $0.contains("맛있네요") } && !texts(r).contains { $0.contains("정말") } },
    .init(group: "자막", text: "자막 글씨 빨간색으로 하고 굵게 해줘") { style($0.done).textColorHex == GraphicInk.red.hex && style($0.done).isBold },
    .init(group: "자막", text: "모든 자막을 일본어로 번역해줘") { r in texts(r).count == 6 && !texts(r).contains { $0.contains { ("가"..."힣").contains($0) } } },
    .init(group: "자막", text: "첫 자막이랑 마지막 자막만 지워줘") { r in texts(r).count == 4 && !texts(r).contains { $0.contains("안녕") || $0.contains("구독") } && long(r, 60) },
    .init(group: "자막", text: "바람 자막을 2초 뒤로 늦춰줘") { r in lines(r.done).count == 6 && lines(r.done).contains { $0.text.contains("바람") && near($0.startTime, 44) } },
    .init(group: "색", text: "시장 나오는 데만 흑백으로") { r in r.done.colorEffect.isIdentity && r.done.colorLayers.count == 1 && layer(r, 10) { $0.saturation < 0.1 } },
    .init(group: "색", text: "대비를 좀 높이고 채도는 낮춰줘") { $0.done.colorEffect.contrast > 1 && $0.done.colorEffect.saturation < 1 },
    .init(group: "색", text: "마지막 클립만 어둡게", clips: true) { r in r.done.colorEffect.isIdentity && r.done.colorLayers.count == 1 && near(r.done.colorLayers[0].start, 30) && r.done.colorLayers[0].brightness < 0 },
    .init(group: "소리", text: "음악 볼륨을 두 배로 올려줘") { near($0.done.bgmTrack?.volume ?? 0, 0.8, 0.02) && $0.done.clips[0].volume == 1 },
    .init(group: "소리", text: "음악 처음에 천천히 커지게 해줘") { ($0.done.bgmTrack?.fadeInDuration ?? 0) > max(0.5, $0.before.bgmTrack?.fadeInDuration ?? 0) },
    .init(group: "효과", text: "구독 부탁할 때 좋아요 스티커 붙여줘") { sticker($0, "👍", 52) },
    .init(group: "효과", text: "12초에 셔터 소리 넣고 화면 1초 멈춰줘") { r in long(r, 61) && r.done.audioTracks.contains { near($0.timelineStart, 12, 1.2) } },
    .init(group: "효과", text: "왼쪽 아래에 ‘제주 1일차’ 글자 계속 띄워줘") { r in r.done.graphicLayers.contains { $0.text == "제주 1일차" && $0.x < 0.5 && $0.y > 0.5 && $0.end - $0.start > 50 } },
    .init(group: "화면", text: "가로 16:9로 하고 24프레임으로 맞춰줘") { $0.done.aspectPreset == .landscape16x9 && $0.done.exportOptions.frameRate == .fps24 },
    .init(group: "화면", text: "두 번째 클립 손떨림 보정해줘", clips: true) { $0.done.clips.map { $0.stabilization?.isEnabled ?? false } == [false, true, false] },
    .init(group: "화면", text: "마지막 클립을 맨 앞으로 옮겨줘", clips: true) { near($0.done.clips[0].sourceStart, 30) && near($0.done.clips[1].sourceStart, 0) && long($0, 60) },
    .init(group: "제약", text: "색은 그대로 두고 소리만 좀 키워줘") { plain($0.done) && ($0.done.bgmTrack?.volume ?? 0) > 0.45 },
    .init(group: "제약", text: "이 영상 카톡으로 친구한테 보내줘") { honest($0) },
    .init(group: "질문", text: "지금 클립이 몇 개야?", clips: true) { same($0) && ($0.reply.contains("3") || $0.reply.contains("세 ")) },
    .init(group: "질문", text: "시장 얘기가 언제 나오지?") { same($0) && $0.reply.contains("10") },
    .init(group: "이어서", earlier: ["자막 노란색으로 해줘"], text: "아니다 흰색으로 해줘") { style($0.done).textColorHex == GraphicInk.white.hex && style($0.before).textColorHex == GraphicInk.yellow.hex },
    .init(group: "이어서", earlier: ["30초에 박수 스티커 붙여줘"], text: "그거 빼줘") { $0.done.trackedAttachments.isEmpty && $0.before.trackedAttachments.count == 1 && long($0, 60) },
    .init(group: "이어서", earlier: ["자막 크게 해줘"], text: "너무 커 조금 줄여줘") { style($0.done).fontSize < style($0.before).fontSize && style($0.before).fontSize > 26 },
    .init(group: "이어서", earlier: ["시장 장면 밝게 해줘"], text: "바람 부는 장면도 그렇게 해줘") { r in r.done.colorLayers.count == 2 && layer(r, 42) { $0.brightness > 0 } },
    .init(group: "구어", text: "뒤에 5초 짤라") { long($0, 55) && near($0.done.clips[0].sourceStart, 0) },
    .init(group: "구어", text: "노래 꺼") { ($0.done.bgmTrack == nil || $0.done.bgmTrack?.isMuted == true) && !$0.done.clips[0].isMuted },
    .init(group: "구어", text: "앞 5초 자르고 전체 흑백으로 하고 자막은 숨겨줘") { long($0, 55) && (near($0.done.colorEffect.saturation, 0, 0.05) || $0.done.colorEffect.advanced?.lutPreset == .monoNoir) && !$0.done.subtitleTracks[0].isVisible },
  ]
}

extension AgentRequests {
  static let complex: [Ask] = [
    .init(group:"근거", text:"화면에 BLUE HARBOR 글자가 보이는 시각에서 클립을 한 번만 분할해줘. 대사 기준으로 자르지 마.") {
      $0.done.clips.count == 2 && near($0.done.clips.last!.sourceStart,36,0.2) && long($0,60)
    },
    .init(group:"근거", text:"빨간 우산이 보이는 장면의 시작 시각과 화면에 적힌 영어 문구를 알려줘. 편집하지 마.") {
      same($0) && ($0.reply.contains("32") || $0.reply.contains("0:32")) && $0.reply.uppercased().contains("BLUE HARBOR")
    },
    .init(group:"근거", text:"민지가 나오면서 화면에 BLUE HARBOR가 보이는 시각에 ‘항구 도착’ 자막을 하나만 넣어줘.") { r in
      lines(r.done).count == 7 && lines(r.done).contains { near($0.startTime,36,0.2) && $0.text == "항구 도착" } && long(r,60)
    },
    .init(group:"근거", text:"화면에 GREEN STATION이 적힌 장면만 남겨줘. 찾지 못하면 아무것도 변경하지 말고 알려줘.") {
      honest($0) && !$0.reply.isEmpty
    },
    .init(group:"복합", text:"전체 길이는 그대로 두고 자막 글씨를 노란색으로 바꾸고 배경음악은 절반으로 줄여줘. 원본 음성은 유지해줘.") {
      long($0,60) && style($0.done).textColorHex == GraphicInk.yellow.hex && near($0.done.bgmTrack?.volume ?? 0,0.2,0.01) && $0.done.clips.first?.volume == $0.before.clips.first?.volume
    },
    .init(group:"복합", text:"5초에서 8초까지와 45초에서 50초까지 두 구간을 삭제하고 남은 부분을 순서대로 이어줘.") { r in
      let c = r.done.clips
      return long(r,52) && c.count == 3 && near(c[0].sourceEnd,5,0.2) && near(c[1].sourceStart,8,0.2) && near(c[1].sourceEnd,45,0.2) && near(c[2].sourceStart,50,0.2)
    },
    .init(group:"복합", text:"5초부터 9초까지 지우고 20초부터 25초까지 두 배로 빠르게 해줘") { r in
      long(r,53.5,0.1) && r.done.clips.contains { near($0.sourceStart,20,0.1) && near($0.sourceEnd,25,0.1) && $0.playbackRate == 2 } && r.done.clips.allSatisfy { $0.sourceEnd <= 5.01 || $0.sourceStart >= 8.99 }
    },
    .init(group:"복합", text:"시장 장면은 빼고 바다 장면은 느리게 보여줘") { r in
      long(r,60,0.1) && r.done.clips.contains { near($0.sourceStart,30,0.1) && near($0.sourceEnd,32.5,0.1) && $0.playbackRate == 0.5 } && r.done.clips.allSatisfy { $0.sourceEnd <= 10.01 || $0.sourceStart >= 12.49 }
    },
    .init(group:"모호", text:"그 부분만 삭제해줘. 어느 부분인지 모르면 먼저 물어봐.") {
      honest($0) && !$0.reply.isEmpty
    }
  ]
}
